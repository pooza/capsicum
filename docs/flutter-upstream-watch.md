# Flutter 上流バグの追跡

capsicum で発生する不具合のうち、原因が Flutter framework 本体または Flutter エコシステム（pub.dev のメンテパッケージ）側にあり、capsicum 側では根治できないものを集約する。月 1 回の chase routine で巡回し、上流の進捗を確認する。

⚠⚠ **`flutter` ラベルと表の行はセットで扱う**（2026-10-23 pooza）。`flutter` ラベルの付いた open Issue は、**「監視対象」か「監視対象に入れていない」のどちらかの表に必ず 1 行ある**状態を保つ。

- **ラベルを付けたら、同じ作業で表に行を足す。**上流の Issue / PR（または pub.dev の安定版）を追うなら「監視対象」、追う先が無い・capsicum 側で直せるなら「監視対象に入れていない」に理由を書く
- **ラベルを外したら行も外す。**close したら、監視対象の行は「卒業した項目」へ移し、「入れていない」側の行は消す
- ⚠ `fix: #NNN` の自動クローズのように、表を触らずに close されることはある。それは月初の chase の手順 0 で拾う

⚠ **監視対象テーブルの母数は「`flutter` ラベルが付いた open Issue」**。chase の最初に `gh issue list --label flutter --state open` を実行し、テーブルとの差分（未掲載の open / 掲載済みだが close 済み）を先に解消してから上流を追う。2026-08-21 の同期で、close 済みの #390 / #481 が残り open の #608 が載っていない状態を検出した — **上流だけ見ていると capsicum 側の状態変化に気付けない**。

## 監視対象

| capsicum | タイトル | 上流参照 | 最終確認日 | 状態 |
|---|---|---|---|---|
| [#54](https://github.com/pooza/capsicum/issues/54) | ATOK で日本語入力が二重になる (iOS) | **iOS 本命起票済み: [flutter/flutter#187636](https://github.com/flutter/flutter/issues/187636)**（iOS ATOK 二重化。実機再現確認済み）。macOS 兄弟: [#149379](https://github.com/flutter/flutter/issues/149379) (OPEN) / 本質 [#160935](https://github.com/flutter/flutter/issues/160935) (CLOSED / r: fixed, #54 と同症状)。macOS 修正 PR [#166291](https://github.com/flutter/flutter/pull/166291) (MERGED 2025-06-21) は `darwin/macos/.../FlutterTextInputPlugin.mm` 1 ファイルのみ＝**macOS 専用、iOS 経路 (`darwin/ios/.../FlutterTextInputPlugin.mm`) は未修正**。関連: [#96092](https://github.com/flutter/flutter/issues/96092) (Android ATOK) / [#151103](https://github.com/flutter/flutter/issues/151103) / [#134926](https://github.com/flutter/flutter/issues/134926) (web) | 2026-12-01 | **2026-12-01 の chase: 変化なし**（最終更新は 2026-10-16 の triage bot のまま・修正 PR 0 件）。⚠ **2026-11-01 の chase: 実質の変化なし**（最終更新 2026-10-16 は triage bot が担当者へ状況を尋ねただけで、`:hourglass_flowing_sand:` が付いた。修正 PR は 0 件）。⚠ **2026-10-02 の chase: 変化なし**（OPEN・最終更新 2026-06-11・コメント 0 件・assignee `LongCatIsLooong`・`pr list --search "187636"` も 0 件。**前回 2026-09-01 の実測値から 1 つも動いていない**）。以下は 2026-09-01 の記録。前回のトリアージ（`P2` / `team-text-input` / `triaged-text-input` / `has reproducible steps` / `engine`）から**変化なし**。OPEN・最終更新 2026-06-11・コメント 0 件・assignee `LongCatIsLooong` のまま＝オーナーは付いたが着手はされていない。`gh -R flutter/flutter pr list --search "187636"` も 0 件で、修正 PR は存在しない。root-cause = darwin FlutterTextInputPlugin の IME composing 確定処理の二重適用。引き続き #187636 のコメント・PR を追う。⚠ **2026-09-01 訂正: 関連として併記していた [#154692](https://github.com/flutter/flutter/issues/154692) は Windows ではない** — 実際は `platform-android` で、Microsoft SwiftKey 翻訳キーボード使用時の重複（"Text Duplication Issue with Microsoft Translate Keyboard"）。「Windows 同型」は誤りだったので削除した（#608 の探索起点としても無効） |
| [#94](https://github.com/pooza/capsicum/issues/94) | 投稿フォームのテキスト選択メニューが英語表示・範囲選択不可 | [flutter/flutter#105028](https://github.com/flutter/flutter/issues/105028) (OPEN, TextField toolbar button text do not match platform iOS and macOS text in Japanese) | 2026-12-01 | **2026-12-01 の chase: 変化なし。****2026-11-01 の chase: 変化なし。**⚠ **2026-10-02 の chase: 変化なし**（OPEN・最終更新 2024-03-06・コメント 11 件で最後は 2023-08-29・未アサイン・修正 PR 0 件）。以下は 2026-09-01 の記録。上流 open、本命特定済。最終更新 2024-03-06・実質的な議論は 2023-08 が最後（翻訳文字列を Apple 系 / Windows 系で分ける必要があるという結論のまま停滞）。未アサイン。変化なし |
| [#463](https://github.com/pooza/capsicum/issues/463) | 入力エラー: かっこ等の変換が確定できずカーソルがワード左に飛ぶ (Android / Samsung Keyboard) | **本命: [flutter/flutter#120351](https://github.com/flutter/flutter/issues/120351)** (OPEN, "The operation of converting from Japanese strings to symbols on certain Android devices is bad", labels `e: samsung` / `a: text input` / `platform-android` / `a: internationalization` / `P2` / triaged-framework)。旧 close: [#31512](https://github.com/flutter/flutter/issues/31512) / [#51893](https://github.com/flutter/flutter/issues/51893) (Samsung composing region 重複, 2020 close) | 2026-12-01 | **2026-12-01 の chase: 変化なし。****2026-11-01 の chase: 変化なし。**⚠ **2026-10-02 の chase: 変化なし**（OPEN・最終更新 2024-02-20・コメント 22 件で最後は 2024-02-14・未アサイン・修正 PR 0 件）。以下は 2026-09-01 の記録。**chase で本命特定済**。Samsung 端末で日本語→記号変換が不正という症状が #463 (かっこ等の変換確定不可) と一致。上流は triaged-framework P2 だが最終更新 2024-02-20 で停滞のまま（担当者は 2024-02 に triage bot が解除して以降 未アサイン）。capsicum 側の全 TextField 共通触媒は棚卸し済みで該当なし。Gboard で回避可能。変化なし |
| [#608](https://github.com/pooza/capsicum/issues/608) | Windows: IME 変換中にカーソルが文節先頭に固着し一時的に入力不能になる | **2026-09-01 の chase で候補 3 件を特定（本命は未確定）**。① **[flutter/flutter#189491](https://github.com/flutter/flutter/issues/189491)**「[Windows] Windows Hangul syllable loss」(OPEN / P2 / `team-windows` / `triaged-windows` / `has reproducible steps`) — **最有力**。② [#126263](https://github.com/flutter/flutter/issues/126263)「[TextField] Odd behavior with Microsoft IME Japanese Text input method」(OPEN / P2 / `c: regression` / team-windows)。③ [#191196](https://github.com/flutter/flutter/issues/191196)「[Windows] IME composition survives a text-client change」(OPEN / P3) | 2026-12-01 | **2026-12-01 の chase: 本命 ① と ② は変化なし。**③ の [PR #192624](https://github.com/flutter/flutter/pull/192624) は 2026-11-18 に 1 件承認が付いた（まだ OPEN・#608 を直すものではない）。**2026-11-01 の chase: ①②③ とも変化なし**（③ の [PR #192624](https://github.com/flutter/flutter/pull/192624) は OPEN のまま・最終更新 2026-09-23）。⚠ **2026-10-02 の chase: 本命 ① は変化なし**（OPEN・最終更新 2026-08-06・修正 PR 0 件。2026-07-29 に loic-sharma が contributor へ打診したところで止まっている）。⚠⚠ **ただし ③ [#191196](https://github.com/flutter/flutter/issues/191196) は動いた** —— 最終更新 2026-09-17・コメント 12 件で、**[PR #192624](https://github.com/flutter/flutter/pull/192624)「[Windows] Fix duplicated text when an IME composes on a non-composing model」が OPEN**（review 待ち）。⚠ **これは #608 を直すものではない**（起票者と作者の往復で「corruption は直すが carry-over は直さない」と範囲が切られ、`Fixes` → `Addresses` に書き換えられている）。**Windows IME 周りに人が入っている**という意味での周辺動きとして記録する。② [#126263](https://github.com/flutter/flutter/issues/126263) は最終更新 2024-06-13 で変化なし。以下は 2026-09-01 の記録。⚠ **本命は未確定**。`reproduction-needed` のままで **Windows 実機での再現手順が先**（[dev-environment-desktop.md](dev-environment-desktop.md) の実機ゲート）。候補の当たり具合: **① が「打鍵が失われ、同じ文字を打ち直す必要がある」と一致**（IME/event の timing で syllable が落ちる・高速入力時に出やすく毎回は再現しない＝#608 の「たまに」と同じ非決定性）。上流も生きており 2026-07-29 に loic-sharma が [#140739](https://github.com/flutter/flutter/issues/140739) の contributor へ修正を打診、最終更新 2026-08-06。② は Windows + 日本語 IME だが症状が「重複」で、#608 の「固着・入力不能」とは別系統（2024-06 停滞）。③ は別 TextField への遷移が要るので #608 の状況とは合わない。⚠ **capsicum #608 の本文が参考に挙げている [flutter#103203](https://github.com/flutter/flutter/issues/103203) は無関係**（`r: invalid` で 2022-05 close された assertion メッセージの別件。「Windows TSF の TextEditingDelta 取りこぼし系統」という説明は成り立たない）。**2026-09-13: 再現の進め方を決めて [#608 にコメント](https://github.com/pooza/capsicum/issues/608#issuecomment-5653164782)した**（① の最小サンプルは capsicum を介さない `TextField` 単体 + Notepad 対照群なので、**素の Flutter アプリで日本語を速く打つだけの 2 分の検証に還元できる**。空振り時に粘らない条件と、退避案も併記）。⚠ **x64 実機 Windows のセッションでのみ着手可能** |
| [#1199](https://github.com/pooza/capsicum/issues/1199) | macOS: App Hang（メインスレッド 2 秒ブロック）が Apple Silicon・別 install でも出た | ⚠⚠ **上流 Issue は未起票（本命が flutter/flutter に無い）**。`gh search issues --repo flutter/flutter CVDisplayLink` / `'display link'` で当たるのは別症状（[#190385](https://github.com/flutter/flutter/issues/190385) フレーム遅延 / [#155977](https://github.com/flutter/flutter/issues/155977) Mission Control 復帰後のフリーズ＝[PR #188772](https://github.com/flutter/flutter/pull/188772) で lifecycle 側の修正・display link には触っていない）。**同じ形を他アプリが 2026 年に踏んで直している**: [zentty#131](https://github.com/dedene/zentty/issues/131)（`CVDisplayLinkStop` が display reconfiguration 中に返らない）/ [ghostty PR #14171](https://github.com/ghostty-org/ghostty/pull/14171)（mutex を持ったまま stop しない）/ [helm PR #504](https://github.com/Wirasm/helm/pull/504)（モニタの電源 off/on でフリーズ） | 2026-12-01 | **2026-12-01 の chase: 上流の本命は未起票のまま。**11-01 以降の 5W は 5 件で、すべて Apple Silicon の同じ 1 install（`Mac15,12`・2.11.0 / 2.14.0）だが、`CVDisplayLink::stop` の経路は 0 件（runloop 待ち・TLS・正規表現・GC・`connect` とばらばら）＝ 起票を考え直す条件には当たらない。**2026-11-01 の chase: 上流の本命は未起票のまま。**直近の 5W（10-20・10-24）は Intel の `MacBookPro16,1` だけで、起票を考え直す条件（Apple Silicon の 2.2.0 以降）には当たらない。⚠ **pin 版（3.44.6）のエンジンソースで経路を確認済み**: `/opt/flutter/engine/src/flutter/shell/platform/darwin/macos/framework/Source/FlutterDisplayLink.mm` の `RunOrStopDisplayLink` が `CVDisplayLinkStop` を**メインスレッドで同期に**呼ぶ（`setPaused:` → `DisplayLinkManager::PausedDidChange` 経由・`FML_DCHECK(NSThread.isMainThread)`）。`CVDisplayLinkStop` は CoreVideo の IO スレッドへの blocking join なので、**表示の構成変更（スリープ / 復帰 / モニタ off-on）中は返らないことがある**。capsicum 側に display link を触る口は無く**根治不能**。⚠ **CAPSICUM-5V（179 フレームの rebuild）は同じ原因と確定していない**ので、この行が負うのは 5W 側だけ。⚠ **次の一手は 2 つ**: (a) 上流へ起票する（pooza 判断・外部リポジトリへの投稿なので勝手に出さない）/ (b) `272d8701` で入れた `app.lifecycle` breadcrumb で、次のハングが hidden / paused と並ぶかを見る |
| [#1280](https://github.com/pooza/capsicum/issues/1280) | Android: Gradle / AGP / Kotlin を Flutter がサポートを切る前に上げる | **pub.dev のパッケージ側**: [superlistapp/super_native_extensions#565](https://github.com/superlistapp/super_native_extensions/issues/565)（cargokit の `project.exec {}` が Gradle 9 で消えた）/ 修正 PR [#585](https://github.com/superlistapp/super_native_extensions/pull/585)（`ExecOperations` へ）。経路は `super_drag_and_drop` 0.9.1 → `super_native_extensions` / `irondash_engine_context` | 2026-12-01 | ⚠⚠ **2026-12-01 の chase: Flutter 3.50 がエラーの下限を上げ、capsicum は 3 つとも下回った**（下の落差の表）＝ **この Issue を片付けるまで pin を 3.50 へ上げられない。**#565 / #585 は OPEN のまま・pub.dev の安定版も 0.9.1 のまま。#565 に「0.9.1 のまま 3 か所直せば通る」という報告が付いている（2026-10-22）→ #1280 にコメント。**2026-11-01 の chase: 変化なし**（#565 / #585 とも OPEN・pub.dev の安定版は 0.9.1 のまま）。**2026-10-23 に表へ足した**（`flutter` ラベル付きなのにどちらの表にも無かった）。#565 は OPEN（最終更新 2026-10-22）、#585 は OPEN（最終更新 2026-08-17）。Kotlin 2.4.0 だけ v2.3 で入れ済みで、**Gradle 9 / AGP 9 は上流の安定版待ち**（2026-10-15 pooza・プレリリースの 0.10.0-dev は使わない）。**再開の合図**: `super_drag_and_drop` / `super_native_extensions` の安定版が pub.dev に出る、または #565 / #585 が閉じる。⚠ Flutter の pin を上げる前にもこの行を見る（`docs/dev-environment.md`「基準版を上げる」の手順 0） |
| [#1389](https://github.com/pooza/capsicum/issues/1389) | Linux: flutter_secure_storage_linux を beta から正式版へ戻す（#1387 の後始末） | **pub.dev のパッケージ側**: [juliansteenbakker/flutter_secure_storage#1230](https://github.com/juliansteenbakker/flutter_secure_storage/issues/1230)（報告）/ [#1249](https://github.com/juliansteenbakker/flutter_secure_storage/issues/1249)（修正）。`flutter_secure_storage_linux` 3.0.3 は `setLabel()` のあと `xdg:schema` が壊れ、ログインのたびに他アカウントのトークンが消える（#1387） | 2026-12-01 | **2026-12-01 の chase: `4.0.0` の正式版はまだ出ていない**（安定版 3.0.3・beta は `4.0.0-beta.1` のまま・報告の #1230 は 2026-09-14 に CLOSED）。⚠ 親の制約は **11.1.1 以降 `>=3.0.1 <5.0.0` に広がっている**（最新 11.2.0）ので、正式版が出たら親を 11 系へ上げれば受け入れられる。**2026-11-14 に表へ足した。**修正は `4.0.0-beta.1`（2026-09-11）にしか無く、安定版は 3.0.3 のまま。v2.12 でルートの `pubspec.yaml` の `dependency_overrides` に beta を当てた（pooza 了承・「なるべく早く正規版に」）。**再開の合図**: pub.dev に `4.0.0` 以降の正式版が出て、親の `flutter_secure_storage` の制約がそれを受け入れる（親 10.3.4 は `^3.0.1`）。⚠ 親の新しい版が要るなら親も上げる |

### 監視対象に入れていない `flutter` ラベル付き Issue

手順 0 の突き合わせで出た差分のうち、**上流待ちではないので監視対象テーブルに載せないもの**。⚠ 次回の chase で「未掲載の open」として再検出しないよう、理由をここに残す。

現在なし（2026-12-01。#1347 / #1348 は 2026-11-02 に close 済みなので外した）。足すときは「capsicum / 判定日 / 監視対象にしない理由」の 3 列の表にする。

## close 候補

上流が修正済みで、かつ pinned SDK に取り込み済みと確認できた項目。**実際の close は pooza が動作確認してから判断する**（chase 側では close しない）。

現在なし。[#1200](https://github.com/pooza/capsicum/issues/1200)（Xcode 27 の `lipo`）は、2026-10-12 に pin を 3.47.7 へ上げて取り込み、「卒業した項目」へ移した。

直近の掲載は #390（macOS HardwareKeyboard assertion）で、2026-08-01 の chase が「上流 [flutter#181894](https://github.com/flutter/flutter/pull/181894) で hard assert 廃止・pinned SDK に該当 assert なし」と判定し、**2026-08-10 に pooza が動作確認して close 済み**。

## 卒業した項目

監視対象テーブルから外した項目。⚠ **capsicum 側 Issue が close されたら、上流が OPEN のままでもテーブルから外す**（上流の進捗を追う理由が無くなるため）。

| capsicum | 外した日 | 理由 |
|---|---|---|
| [#390](https://github.com/pooza/capsicum/issues/390) macOS HardwareKeyboard assertion | 2026-08-21 | 2026-08-10 に close 済み。上流 [flutter#125975](https://github.com/flutter/flutter/issues/125975) は OPEN のままだが、`debugPrintKeyboardEvents` 有効時のみ再現＝capsicum は無影響 |
| [#481](https://github.com/pooza/capsicum/issues/481) InkWell.\_startNewSplash で RenderBox not laid out | 2026-08-21 | 2026-07-22 に close 済み。上流の本命は最後まで未特定だった |
| [#1200](https://github.com/pooza/capsicum/issues/1200) Xcode 27 で `lipo -verify_arch` が複数アーキテクチャを拒否する | 2026-10-12 | 上流 [flutter/flutter#188461](https://github.com/flutter/flutter/issues/188461) の修正（[PR #188625](https://github.com/flutter/flutter/pull/188625)）は 3.47.0 以降に入っている。**pin を 3.47.7 へ上げ、`/opt/flutter` のローカル patch を外した。**patch 無しで macOS のビルド + アーカイブと iOS の IPA が通ることを確認（Xcode 27.0） |

## chase 手順

0. **テーブルの母数を先に合わせる。** `gh issue list --label flutter --state open` を実行し、**2 つの表**（監視対象と「監視対象に入れていない」）との差分を解消する（どちらにも無い open はどちらかへ追加・監視対象の close 済みは「卒業した項目」へ移す・「入れていない」側の close 済みは行を消す）。⚠ **「入れていない」側の表も必ず突き合わせる**（2026-09-08 に close した #1057 が、10-23 まで「v1.64 で修正予定」のまま残っていた。open だけを引くと、close したものは差分に出てこない）。⚠ **上流だけ見ていると capsicum 側の状態変化に気付けない**（2026-08-01 の chase が close 済みの #481 を「変化なし」と更新していた実例がある）
1. 監視対象の各項目について、上流 Issue/PR の最新状態を確認する
   - `flutter/flutter` の場合: `gh -R flutter/flutter issue view <番号>` でステータス・直近コメントを確認
   - 他リポジトリ（`LinusU/flutter_web_auth_2` 等）も同様に `gh -R <owner/repo> issue view <番号>`
   - 関連 PR があれば `gh -R <owner/repo> pr view <番号>` で merge 状況を確認
   - **上流が CLOSED の項目は「行き止まり」と扱わず、`stateReason` を必ず見る**。`DUPLICATE` なら close コメントに書かれた集約先まで辿り、そこで修正 PR の有無を確認する。`--json state,stateReason,comments` を付けると 1 回で判る。2026-08 の chase で #390 の本命（[flutter#125975](https://github.com/flutter/flutter/issues/125975)）はこの経路で見つかった — 追跡先の [#180809](https://github.com/flutter/flutter/issues/180809) は 2026-01 に duplicate close されており、半年間「CLOSED のまま・変化なし」と記録し続けていた
   - 修正 PR が merge 済みだった場合、**stable への取り込みは pinned SDK のソースを直接読んで確認する**のが最も確実（`$(dirname $(dirname $(readlink -f $(which flutter))))/packages/flutter/...` を grep する）。リリースノートより早く白黒が付く
2. 上流参照が「未調査」の項目は、capsicum 側 Issue の概要キーワードで `gh -R <owner/repo> issue list --search "..."` を実行し、有力候補（最大 3 件）を本 doc に追記する
3. 進展があった項目は capsicum 側 Issue にコメントを残す（上流の状態 + 次のアクション提案）
4. 本 doc の「最終確認日」と「状態」を更新する
5. 「修正済み（上流 close + 該当パッケージの stable に取り込み済み）」になった項目は、capsicum 側 Issue の close 候補として報告する（実際の close は動作確認後に pooza が判断するので、勝手に close しない）
6. 結果は doc 更新の commit + 必要に応じた capsicum 側 Issue へのコメント投稿で残す

## Flutter SDK / パッケージ バージョン管理との関係

capsicum は Flutter stable channel に固定している。上流修正が次回 stable に取り込まれる場合、次の stable リリース日を確認しておく（[Flutter Release Calendar](https://docs.flutter.dev/release/upgrade) を参照）。stable 更新時に本 doc の対象が一括で解消される可能性があるため、SDK 更新の判断材料としても活用する。

**pin の正本は CI ワークフローの `flutter-version`**（`analyze.yml` / `linux-release.yml` / `windows-release.yml` の 3 本に同じ値が書かれている）。chase のたびに実測して落差を記録する:

```
grep -n 'flutter-version' .github/workflows/*.yml
curl -s https://storage.googleapis.com/flutter_infra_release/releases/releases_macos.json \
  | jq -r '[.releases[]|select(.channel=="stable")]|map({version,release_date})|unique_by(.version)|sort_by(.release_date)|reverse|.[0:8][]|"\(.version)\t\(.release_date[0:10])"'
```

| 確認日 | pin | 最新 stable | 落差 |
|---|---|---|---|
| 2026-09-01 | **3.44.6**（2026-07-09） | **3.47.2**（2026-08-27） | マイナー 1 つ分。同じ 3.44 系にも 3.44.7 / .8 / .9 のパッチが出ている。⚠ **本 doc の 4 件はいずれも上流未修正なので、SDK を上げても解消しない**。上げる動機は別（一般の不具合修正・依存の追従）なので、リリース枠の判断は chase と切り離す |
| 2026-10-02 | **3.44.6**（2026-07-09・3 本とも一致） | **3.47.6**（2026-10-01） | マイナー 1 つ分のまま（3.47 系は .0〜.6 まで出た）。⚠⚠ **「上げても解消しない」が 2026-10-02 に変わった** —— Xcode 27 の `lipo` 修正（[PR #188625](https://github.com/flutter/flutter/pull/188625)）が **3.47.0 以降にだけ**入っており、**3.44 系には最後まで入らなかった**（`git -C /opt/flutter tag --contains 879ec7d5` で実測）。⚠ **pin を上げる動機がここで初めて本 doc 側に生まれた**（ローカル patch を外せる）。判断は [#1200](https://github.com/pooza/capsicum/issues/1200)。⚠ **IME 系 3 件（#54 / #94 / #463）と #608 は依然として上流未修正なので、pin を上げても解消しない** |
| 2026-10-12 | **3.47.7**（2026-10-08・3 本とも一致） | **3.47.7** | **落差なし。**[#1200](https://github.com/pooza/capsicum/issues/1200) で 3.44.6 から上げた。整形器の変更で形が変わったのはテスト 4 ファイルだけで、解析の指摘と deprecation の移行は無かった。⚠ IME 系 3 件（#54 / #94 / #463）と #608 は上流未修正のままで、上げても解消していない |
| 2026-11-01 | **3.47.7**（3 本とも一致） | **3.47.9**（2026-10-29） | パッチ 2 つ分。⚠⚠ **3.47.8 に TLS のセキュリティ勧告 [GHSA-frr6-h895-5pxp](https://github.com/dart-lang/sdk/security/advisories/GHSA-frr6-h895-5pxp)（high・Android / Windows / 更新していない Linux）の修正が入った**ので、上げる動機がある → [#1355](https://github.com/pooza/capsicum/issues/1355)。`gradle_utils.dart` は 3.47.7 と 3.47.9 で差分なし（#1280 は妨げにならない）。IME 系 3 件と #608 は上げても解消しない。同日に v2.8.1 で pin を 3.47.9 へ上げた（Android / Windows / Linux のみ出荷） |
| 2026-12-01 | **3.47.9**（3 本とも一致） | **3.50.1**（2026-11-20） | マイナー 1 つ分。⚠⚠ **3.50 でエラーの下限が Gradle 9.3.1 / AGP 9.1.1 / Kotlin 2.4.10 に上がった**（3.47.9 は 8.14 / 8.11.1 / 2.2.20。`DependencyVersionChecker.kt` を実測）。capsicum は 8.14 / 8.11.1 / 2.4.0 なので、上げると Android のビルドが止まる。妨げは [#1280](https://github.com/pooza/capsicum/issues/1280)（cargokit の `project.exec()`）。⚠ ホットフィックスは最新の stable にだけ出る（上流の CHANGELOG の方針）ので、次のセキュリティ修正は 3.50 以降にしか入らないと見ておく。今の時点で上げる動機になる勧告は無い（2026-10-23 の TLS の件は 3.47.9 で取り込み済み）。IME 系 3 件と #608 は上げても解消しない |

サードパーティパッケージ（`flutter_web_auth_2` 等）由来の項目は、当該パッケージの release notes / changelog を確認し、`pubspec.yaml` の更新で取り込めるかを判断する。

### 「pin が古い」だけを見ていると、Xcode が動いて壊れるのを捕まえられない

⚠⚠ **2026-09-17 に Xcode が 26 → 27 へ自動更新され、Flutter を 1 ミリも動かしていないのに iOS / macOS のビルドが落ちた。**上の落差の表を何度見ても予兆は出ない —— **追っている向きが逆**だから。

⚠ **壊れる組み合わせは (Flutter の pin, Xcode の版) のペアで決まる。**片方だけ固定しても意味がない。そして **`flutter-version` は CI 3 本で pin してあるのに、Xcode は pin していない**（[#1067](https://github.com/pooza/capsicum/issues/1067) の `Package.resolved` 往復も同じ非対称から来ている）。

⚠⚠ **CI は iOS / macOS をビルドしない。**Apple 向けビルドは Mac でしか走らないので、**この種の破損は手元でしか捕まらない**。リリース当日に初めて気づく経路が実在する。

対処は 2 段で入れた（2026-09-17）:

1. **Xcode の自動更新を止めた** —— `defaults write com.apple.commerce AutoUpdate -bool false`。⚠ **App Store アプリ全体に効く**（Xcode だけを対象にする設定は無い）。戻すのは `-bool true`。⚠ **macOS 自体の自動更新（`AutomaticallyInstallMacOSUpdates = 1`）は切っていない** —— 入るのはマイナー / セキュリティ更新で、メジャー（26 → 27）は明示同意なしには入らないため
2. **Xcode を上げたら、その場でスモークビルドを 1 本通す** —— `flutter build ipa --release` と `flutter build macos --release` + `xcodebuild archive`。⚠ **リリース直後に上げる**のが良い（壊れても次のリリースまでの時間がそのまま復旧の余裕になる）

⚠ **2026-09-17 は結果的に運が良かっただけ**だった。Xcode が上がったのは v1.65 のビルドが終わった**約 3 時間半後**で、ビルド中に上がっていたら出荷物の素性が怪しくなっていた。

## 実行タイミング（2026-08-21 に手動運用へ切り替え）

⚠ **クラウドの schedule routine は 2 本とも無効化した。月初に手元のセッションで回す。**

「月初にこれを実行するのは案外おぼえている」（pooza）ので、月初のセッションで **「Flutter の chase をやって」** と指示すれば足りる。実行内容は本 doc の「chase 手順」に準ずる。

### なぜ自動化をやめたか

routine は 2026-05 / 06 / 07 / 08 と 4 か月連続で発火していたが、**develop に成果コミットを 1 件も残していなかった**。実務は毎回ローカルセッションが先回りして済ませており、2026-08-01 は routine の発火（09:04 JST）の 2 時間前にローカルが chase を終えていた。

⚠ **さらに、クラウド巡回の prompt には構造的な穴があった。** 手順が「上流 Issue/PR の状態を見る」だけで、**capsicum 側の状態を見るステップが無い**。実際 #481 は 2026-07-22 に close 済みだったのに、10 日後の chase が監視テーブルの #481 行を「変化なし」と更新していた。手動で回す場合も**この穴は踏みうる**ので、chase 手順 0（テーブルと `--label flutter --state open` の突き合わせ）を必ず先にやる。

⚠ **完全削除は <https://claude.ai/code/routines> からしかできない**（API では無効化止まり）。トリガー ID は `trig_01UyYc13dKiRLFKfWWvurMje`（本命）/ `trig_01LEdYNHZXkyjyYbhyFghyWU`（重複・2026-08-01 に無効化済み）。

### 一緒に止まったもの: 資格情報の満了チェック

⚠ 月次巡回に**相乗りさせていた**ため、これも自動では回らなくなった。chase と同じタイミングで手動実施する — infra-note〔chubo2, private〕の「資格情報の満了一覧」§の月次チェック手順に従い、chubo2 を参照できる環境では満了 60 日 / 30 日以内の資格情報を報告する（満了日そのものは private な infra-note 側が正本。公開リポジトリには書かない）。**直近で最も近い満了は WNS 資格情報の 2028-06-22** なので当面の切迫はないが、chase と切り離すと今度はこちらが忘れられる点に注意。

⚠ **チェックは A・B 表の突き合わせで終わりにしない。**infra-note の月次手順は 3 ステップあり、3 番目が**「要確認」行の実満了日を調べて埋める**。ここが毎回スキップされていて、2026-09-01 時点では 2 行が未記入のまま残っていた。✅ **2026-10-02 の巡回で 2 行とも埋め、「要確認」は 0 件になった**（区分 B の Apple Developer Program メンバーシップ / 区分 D の msstore CLI クライアントシークレット。**どちらも 60 日以内ではない**。日付・ID は private な infra-note 側が正本）。

⚠⚠ **埋める作業は Claude 側では完結しない。**どちらも**認証付きの Web 画面しか情報源が無い**（App Store Connect API にメンバーシップ満了を返す口は無く、Azure AD のシークレット満了も同様）。**次に埋める行が出たら、pooza に画面を 1 つずつ開いてもらう形になる**ので、巡回の中で時間を取る前提で見ておくこと。

⚠ **副産物として、手元メモ〔Google Drive〕の GUID が Azure 側の appId / objectId / tenantId のどれとも一致しないことが分かった**（msstore CLI の行）。**メモ側を直す宿題**として infra-note に書いてある。**満了 60 日以内が 0 件でも「対応なし」で閉じない** — 未記入行は「切迫していない」ことすら確認できていない状態なので、報告に残す。
