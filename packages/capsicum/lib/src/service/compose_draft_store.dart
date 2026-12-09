import 'dart:async';
import 'dart:convert';

import 'package:capsicum_core/capsicum_core.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  });

  bool get hasText => text.isNotEmpty;

  /// [field] を利用者が選んだか (#1195)。⚠ **旧スロット（[chosen] が null）は
  /// 「選んだ」に倒す**（上の doc）。
  bool isChosen(String field) => chosen == null || chosen!.contains(field);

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
  /// ⚠ **宛先があるなら空ではない** (#1264)。自動保存が効く画面（まっさらな
  /// 新規投稿）では、宛先は利用者が足したものしか入らない ＝ 入力そのもの。
  bool get isEmpty =>
      text.isEmpty &&
      cwText.isEmpty &&
      !cwEnabled &&
      attachmentCount == 0 &&
      attachments.isEmpty &&
      recipientIds.isEmpty &&
      !(chosen?.isNotEmpty ?? false);
}

/// 下書きの書き込みが拒まれた (#1011)。
///
/// `SharedPreferences` の setter は失敗しても投げず false を返すので、ここで
/// 例外へ翻訳する。**意図的な no-op（破棄済み・世代ズレ）と同じ null にしない**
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
/// ## 世代印 (#969)
///
/// **インスタンスは 1 コンポーズ画面につき 1 つ**だが、同じアカウントのスロット
/// は共有される。デスクトップでは Ctrl+N / メニューバーからコンポーズ画面を
/// 重ねて開けるため、別画面が [clear]（投稿・サーバー下書き保存）したあとに
/// 古い画面が離脱時保存 (#966) を走らせると、消したはずの本文が書き戻って二重
/// 投稿の種になる。スロットに世代印を持たせ、**自分が最後に同期した世代と
/// スロットの現世代がズレていたら書き戻さない**。
///
/// ⚠⚠ **その代償として、古い画面の「まだ保存していない入力」も捨てる** (#976)。
///
/// A で書きかけ → B で投稿 → A を閉じる、という並びだと、A の書きかけは保存
/// されずに消える。A が最後に自動保存できたところまでは残るが、そのあとの打鍵
/// は失われる。**「消したはずの本文が復活する」と「書きかけが保存されない」の
/// どちらを取るか**という話で、前者は二重投稿につながるのでこちらを選んでいる。
///
/// これは**スロットがプロセスに 1 枠しか無いことの必然**で、世代印の実装を
/// 変えても解けない。解消するなら「画面ごとに独立したスロットを持つ」— つまり
/// #964 のアカウント別スロットをさらに画面別へ広げる筋になる。
///
/// ⚠ **捨てたことを画面が黙っていないか気にすること。**[save] は世代ガードで
/// 弾いたとき null を返すだけなので、呼び出し側がそれを無視すると
/// 「自動保存 hh:mm」を出したまま固まる（#1012 で扱っている）。
class ComposeDraftStore {
  /// [accountKey] は `AccountKey.toStorageKey()`。null なら旧グローバルスロット。
  ComposeDraftStore({this.accountKey});

  /// スロットを分けるアカウント識別子 (#964)。
  final String? accountKey;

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

  /// スロットの世代印 (#969)。[clear] のたびに +1 する。各インスタンスは
  /// [restore] / [save] で見た世代を [_syncedGeneration] に覚え、[save] 時に
  /// 現世代とズレていたら（＝別画面が [clear] したあと）書き戻さない。
  static const generationKey = 'compose_draft_generation';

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
  ];

  bool _discarded = false;
  int? _syncedGeneration;
  bool _superseded = false;

  /// [save] / [clear] / [restore] を**このインスタンスの中で直列化する**
  /// (Codex P2 / PR #1016)。
  ///
  /// ⚠⚠ **「割り込みを検出して後始末する」設計は破綻する。**それぞれが
  /// `SharedPreferences` への往復を何度も挟むので、片方の書き込みがもう片方の
  /// 削除の合間に着地しうる。v1.60 のリリース前レビューでこれを見つけ、
  /// 「取消に追い越された save は自分の書き込みを消す」形で塞いだが、**その
  /// 片づけ自体が次の破壊を作った**:
  ///
  /// 1. save#1 が走行中
  /// 2. 取消 (`clear(discard: false)`) が世代を進めて完走
  /// 3. ユーザーが書き直し、save#2 が**新しい本文を保存して完了**
  /// 4. そこへ save#1 が追いつき、`_removeAll` が**save#2 のぶんごと消す**
  ///
  /// 画面は save#2 の「自動保存 hh:mm」を出したまま、再起動すると何も戻らない。
  ///
  /// 検出して直すのではなく**重ならないようにする**。順番に流せば、どの操作も
  /// 「直前の操作が終わった状態」だけを見ればよくなり、上の分岐そのものが
  /// 起きなくなる。
  Future<void> _queue = Future<void>.value();

  /// [body] を、このインスタンスの直前の操作が終わってから実行する。
  Future<T> _serialized<T>(Future<T> Function() body) {
    final previous = _queue;
    final done = Completer<void>();
    _queue = done.future;
    // ⚠ 前の操作が投げても列を止めない（[save] は書き込み拒否で投げる）。
    return previous
        .catchError((_) {})
        .then((_) => body())
        .whenComplete(done.complete);
  }

  /// [clear] を通ったあとかどうか。
  bool get discarded => _discarded;

  /// **別のインスタンスがこのスロットを [clear] した**あとかどうか (#1012)。
  ///
  /// [save] の世代ガードが弾いたら true になる。
  ///
  /// ⚠ **恒久ではない (v1.60 レビュー)。**初版の doc は「ズレは恒久」と書いて
  /// いたが、この画面自身の「取消」(`clear(discard: false)`) は世代を進めて
  /// **自分の印も合わせる**ので、そこから保存は復活する。latch したままにすると
  /// **保存できているのに「自動保存は停止中」を出し続ける**という、#1012 が
  /// 直そうとした食い違いの逆向きが残る。[save] が書き戻せたら false へ戻す。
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

  String _k(String base) => accountKey == null ? base : '${base}_$accountKey';

  /// 現在の入力を保存する。[clear] 済みなら何もしない。
  ///
  /// 投稿成功・サーバー下書き保存はどちらも [clear] の直後に画面を閉じるため、
  /// 離脱時の自動保存 (#966) がそのまま走ると**消したはずの本文が書き戻る**。
  /// 破棄済みを覚えて no-op にすることで、経路の順序に依存しなくなる。
  ///
  /// さらに、**別インスタンスが [clear] してスロットの世代が進んでいたら**書き
  /// 戻さない (#969)。
  ///
  /// 保存した時刻を返す（画面の「自動保存 12:34」に使う）。**意図的な no-op**
  /// （破棄済み・世代ズレ）では null。⚠ **時刻は呼び出し側が渡す** —
  /// `DateTime.now()` を内部で呼ぶとテストで固定できない。
  ///
  /// ⚠ **書き込みが拒まれたら [ComposeDraftSaveException] を投げる (#1011)。**
  /// null と混ぜると、呼び出し側が「意図した no-op」と区別できず、失敗が観測も
  /// 通知もされないまま**古い保存時刻が表示に残る**（Codex P2 / PR #1013）。
  Future<DateTime?> save(ComposeDraft draft, {required DateTime now}) =>
      _serialized(() => _save(draft, now: now));

  Future<DateTime?> _save(ComposeDraft draft, {required DateTime now}) async {
    if (_discarded) return null;
    final prefs = await SharedPreferences.getInstance();
    final current = prefs.getInt(_k(generationKey)) ?? 0;
    // 一度でも同期していて（restore/save 済み）、その後に別画面が clear で世代を
    // 進めていたら、こちらの書き戻しは stale なので捨てる。まだ同期していない
    // （null）場合は現世代を採用して通常どおり保存する。
    if (_syncedGeneration != null && _syncedGeneration != current) {
      // ⚠ **恒久的にズレたことを覚える (#1012)。**`_syncedGeneration` を現世代へ
      // 進めない設計なので、一度ここへ来た画面は二度と保存できない。黙って
      // null を返すだけだと、呼び出し側は「保存できた最後の時刻」を出したまま
      // 固まる。
      _superseded = true;
      return null;
    }
    // ⚠⚠ **空の下書きは書かずに消す (#1195)。**`PopScope` の離脱時保存は無条件に
    // 走るので、**フォームを開いて何も打たずに閉じるだけ**でここへ来る。本文に
    // `''` を書くと、`_read` の「キーが無ければ下書きなし」判定を抜けて**以後
    // ずっと「下書きあり」**になり、触っていない公開範囲が固定されていた。
    //
    // ⚠ **残っているぶんも消す**（`_removeAll`）。書かないだけだと、前回までの
    // 本文が残って「消したのに戻る」になる。添付が先に同じ形にしてある (#1130)。
    //
    // ⚠ **null を返す** —— 意図的な no-op なので、呼び出し側は「自動保存 hh:mm」を
    // 出さない（世代ガードや破棄済みと同じ扱い）。
    if (draft.isEmpty) {
      await _removeAll(prefs, _k);
      return null;
    }

    // ⚠ **書けたかどうかを見る (#1011)。**`setString` 等は失敗しても throw せず
    // false を返す。捨てていたため、**書けていないのに画面へ「自動保存 12:34」**
    // が出ていた。ユーザーはそれを信じてアプリを終了し、本文を失う。
    // 拒否は下で例外へ翻訳する（意図的な no-op と同じ null にしない）。
    var ok = true;
    ok = await prefs.setString(_k(textKey), draft.text) && ok;
    ok = await prefs.setString(_k(cwTextKey), draft.cwText) && ok;
    ok = await prefs.setBool(_k(cwEnabledKey), draft.cwEnabled) && ok;
    ok =
        await prefs.setInt(_k(attachmentCountKey), draft.attachmentCount) && ok;
    // ⚠ **空なら書かずに消す (#1130)。**前回のぶんが残ると、添付を全部外した
    // あとの復元で消したはずの画像が戻る。
    if (draft.attachments.isEmpty) {
      await prefs.remove(_k(attachmentsKey));
    } else {
      ok =
          await prefs.setString(
            _k(attachmentsKey),
            jsonEncode([for (final a in draft.attachments) a.toJson()]),
          ) &&
          ok;
    }
    ok = await prefs.setBool(_k(sensitiveKey), draft.sensitive) && ok;
    ok = await prefs.setBool(_k(localOnlyKey), draft.localOnly) && ok;
    ok = await prefs.setString(_k(savedAtKey), now.toIso8601String()) && ok;
    if (draft.scope != null) {
      ok = await prefs.setString(_k(scopeKey), draft.scope!.name) && ok;
    } else {
      await prefs.remove(_k(scopeKey));
    }
    // 利用者が自分で選んだ設定 (#1195)。⚠ **null（旧スロット）では書かない** ——
    // 消すと「分からない＝全部選んだ」に戻ってしまい、せっかく立てた印が消える。
    if (draft.chosen != null) {
      ok =
          await prefs.setStringList(
            _k(chosenKey),
            draft.chosen!.toList()..sort(),
          ) &&
          ok;
    }
    // 指名の宛先 (#1264)。⚠ **空なら書かずに消す** —— 前回のぶんが残ると、
    // 外したはずの宛先が次の復元で戻る（添付と同じ形・#1130）。
    if (draft.recipientIds.isEmpty) {
      await prefs.remove(_k(recipientsKey));
    } else {
      ok =
          await prefs.setStringList(_k(recipientsKey), draft.recipientIds) &&
          ok;
    }
    // 世代印は書き込みの成否と別（このスロットに触った事実は変わらない）。
    //
    // ⚠⚠ **await をまたいだ間に [clear] が進めた印を巻き戻さない (v1.60 レビュー)。**
    // 上の 8 回の書き込みは platform channel 往復なので、その最中に同じ画面の
    // 「取消」(`clear(discard: false)`) が走ると、あちらは `_syncedGeneration`
    // を N+1 へ進める。ここで無条件に `current`(= N) を代入すると印が巻き戻り、
    // **以降の save が毎回「世代ズレ」で捨てられて、その画面の自動保存が恒久的に
    // 死ぬ**（#1008 が塞いだ「取消のあとの本文が黙って消える」が別経路で戻る）。
    final synced = _syncedGeneration;
    if (synced != null && synced > current) {
      // ⚠ **[_serialized] があるので、同一インスタンスの `clear` に追い越される
      // ことはない。**ここへ来るのは `restore` が別インスタンスの進めた世代を
      // 読み込んだ場合など。印を巻き戻さず、成功時刻も返さない。
      //
      // ⚠⚠ **ここで書いたものを消してはいけない (Codex P2 / PR #1016)。**
      // v1.60 のリリース前レビューでは「追い越された save は自分の書き込みを
      // 片づける」形にしたが、その時点で**もっと新しい save が着地している
      // 可能性**があり、スロットを一括削除するとそれごと消える。画面は新しい
      // 保存の「自動保存 hh:mm」を出したまま、再起動すると何も戻らない。
      // 掃除は世代を進めた当人（[clear]）の仕事。
      return null;
    }
    _syncedGeneration = current;
    // 書き戻せた＝この画面はまだ現役。停止表示を解く（下の [superseded] 参照）。
    _superseded = false;
    if (!ok) {
      throw const ComposeDraftSaveException(
        'shared preferences rejected write',
      );
    }
    return now;
  }

  /// 保存済みの入力を読む。何も保存されていなければ null。
  ///
  /// アカウント別スロットが空で旧グローバルスロットに中身があれば、**このアカ
  /// ウントへ引き取る** (#964)。移行は 1 度きり（旧キーを消すため）。
  Future<ComposeDraft?> restore() => _serialized(_restore);

  Future<ComposeDraft?> _restore() async {
    final prefs = await SharedPreferences.getInstance();
    _syncedGeneration = prefs.getInt(_k(generationKey)) ?? 0;

    var draft = _read(prefs, _k);
    if (draft == null && accountKey != null) {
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

  Future<void> _removeAll(
    SharedPreferences prefs,
    String Function(String) key,
  ) async {
    for (final base in _allKeys) {
      await prefs.remove(key(base));
    }
  }

  /// 保存済みの入力を捨てる（投稿成功・サーバー下書き保存の後）。
  ///
  /// 世代を進めるので、重ねて開いている別画面の [save]（古い本文の書き戻し）が
  /// 以降無効になる (#969)。世代印そのものは残す。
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
    final prefs = await SharedPreferences.getInstance();
    final next = (prefs.getInt(_k(generationKey)) ?? 0) + 1;
    final advanced = await prefs.setInt(_k(generationKey), next);
    // 世代を進めた当人なので、自分の印も進める。放っておくと世代ガード (#969)
    // が**自分自身の**以降の保存を stale と見て捨てる。
    //
    // ⚠ **書き込みが拒まれても進める。**`SharedPreferences` は setter の結果に
    // 関わらず**プロセス内のキャッシュを先に更新する**（`_setValue` は
    // `_preferenceCache[key] = value` してからストアを呼ぶ）ので、拒否されても
    // このプロセスの `getInt` は新しい世代を返す。ここで印を据え置くと、以降の
    // [save] が毎回「世代ズレ」の no-op になり、**取消のあとの本文が黙って
    // 保存されない**（#1008 と同じ症状が別経路で戻る）。永続化の失敗は戻り値で
    // 伝える。
    if (!discard) _syncedGeneration = next;
    var removed = true;
    for (final base in _allKeys) {
      removed = await prefs.remove(_k(base)) && removed;
    }
    return advanced && removed;
  }

  /// アカウント削除時にそのスロットを掃除する (#964)。放っておくと孤児キーが
  /// 溜まり、同じ `@user@host` で入り直したときに他人の書きかけのように見える。
  ///
  /// ⚠ **世代印まで消す。**アカウントごと居なくなるので、残す意味がない。
  static Future<void> clearForAccount(String accountKey) async {
    final prefs = await SharedPreferences.getInstance();
    for (final base in [..._allKeys, generationKey]) {
      await prefs.remove('${base}_$accountKey');
    }
  }
}
