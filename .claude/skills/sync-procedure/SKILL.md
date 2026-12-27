---
name: sync-procedure
description: capsicum のセッション開始時の同期。git / Issue / PR / ユーザーフィードバック / マイルストーン / Codex / Sentry / 関連リポジトリを順に確認し、MEMORY.md を更新して報告する。「進捗を同期して」と言われたらこれを回す。capsicum-relay も同列に扱う。
disable-model-invocation: true
---

# セッション開始時の同期手順

会話の最初に「進捗を同期してください」等の指示があった場合、以下の手順を実行する。

⚠⚠ **正本はこのファイル (#1114)。**[docs/sync-procedure.md](../../../docs/sync-procedure.md) はここへのポインタ。**手順を直すときはこちらだけを直す。**

⚠ 作業中にセッションが切れて「続きをやって」と言われた場合は、**この手順は回さない**。[resume-work](../resume-work/SKILL.md) が別にある。

## 0. コマンドの書き方（許可確認を出さないための約束）

⚠⚠ **同期を回す前に [docs/dev-environment.md](../../../docs/dev-environment.md) の「コマンドの書き方」を読む。**`jq` を使う / `cd` しない / `gh` の書き込みに `--repo` を付ける / 絶対パスで呼ばない。**同期はほぼ定形作業なので、許可確認 0 回で完走できる形に揃える。**

⚠ 端末側の設定（`auto` モード・`autoMode` の書き分け）は同ファイルの「Claude Code の権限設定」が正本。**書き方を守っても設定が無ければ確認は消えない**ので、新しい端末では設定を先に済ませる。

## 0-2. 進捗の出し方（無言にしない・#1228）

⚠⚠ **数分に 1 回は何か文字が出ている状態を保つ。**2026-10-05 の同期で、約 30 分のあいだツール呼び出しが 35 回あったのに、出したテキストは 2 回だけだった。⚠ **並列でツールを投げるのは続けてよい** —— 切るのは無言の連鎖だけ。

- **各ステップの区切りで 1 行出す。**「§2 の git / CI は緑。次は Issue を見ます」程度でよい
- ⚠⚠ **手順から外れたことを始めるときは、始める前に必ず 1 行出す。**「Sentry に判定を作り直すべき山が 1 件あるので、母数を詰めます（数分かかります）」の形。**イレギュラーほど先に言う** —— 待っている側には、定形の 1 件と調査の 12 件が区別できない
- **進捗が 0 件の回ほど効く。**何に時間を使ったかは step 10 で書くが、**待っている間は分からない**ので、最後の報告だけでは「30 分かけて変化なし」に見える

⚠ これは新しい規約ではない（2026-08-10 指摘・メモリ `feedback_progress_updates_while_working`）。読んで守る側に置いたまま同期の場で破ったので、手順書へ移した。⚠⚠ **それでも破るなら、次は報告を step として番号で切る** —— 無言の長さは機械で測れないため、フック化では止まらない。

## 1. プロジェクトガイドの読み込み

- `docs/CLAUDE.md` を読む（プロジェクトのルール・構造・履歴の正本）
- インフラノート `~/repos/chubo2/docs/infra-note.md` を読む（サーバー構成・デプロイ手順）

  ⚠⚠ **全文を読むのは chubo2 に差分があるときだけ**（#1227）。36KB あり、**変わっていない回も毎日読み直していた**。⚠ ステップ 8 の chubo2 の差分確認を、ここで先に済ませる:

  ```sh
  git -C ~/repos/chubo2 fetch origin && git -C ~/repos/chubo2 log HEAD..origin/main --oneline
  ```

  - **差分あり** → 全文を読む
  - **差分なし** → 冒頭のドキュメント索引（表）と運用方針の節だけでよい
  - ⚠⚠ **「読まない」にはしない。**インフラの前提を知らずに同期を回すと、relay のデプロイ判定を誤る。狙いは「変わっていないものを毎日読み直さない」ことだけ
- `MEMORY.md` は自動ロードされるので、両者の整合性を意識する

## 2. リモートとの同期・状態確認

- `git fetch origin` — **最初に必ず実行**。リモートが正本であり、ローカルの状態を信用しない
- `git log HEAD..origin/develop --oneline` — リモートに未取り込みのコミットがないか確認。差分があれば pull を検討
- `git log --oneline -10` — 直近のコミット履歴
- `git tag --sort=-creatordate | head -5` — 直近のリリースタグを確認
- `gh release list --limit 5` — 最近の GitHub Releases を確認
- `gh api repos/pooza/capsicum/milestones --jq '.[] | "\(.title) \(.state) \(.closed_at // "open")"'` — マイルストーンの open/closed 状態を確認
- **`gh run list --workflow=analyze.yml --branch develop --limit 3` で CI の緑/赤を確認する。**赤なら**その場で直す**。develop は PR を経ずコミットが積まれるため、`dart format` / `dart analyze` の失敗が誰にも気付かれないまま残りうる。2026-08-05 の同期で、#934 のコミット以降 2 日間 format 失敗のまま develop が進んでいたのを発見した

  ⚠⚠ **同期の中で CI の完了を待たない**（2026-12-21 pooza「本題を話すまでに 10 分も待ちたくない」）。ここで見るのは**前回までの push の結果だけ**。同期の途中で自分が push した分は、手元のガードのテスト（step 9）を通したら**待たずに報告へ進み**、結果は次の同期のこの項目で見る。⚠ `gh run watch` などの待ち受けを、前景でも背景でも走らせない（背景でも、終わったときに割り込む）

  ⚠⚠ **この応答は push した瞬間の真実を返さない**（2026-10-01 に 2 つの形で踏んだ）。**件数で判断しないこと**:

  - **push 直後は run がまだ無い。**「0 件になるのを待つ」形の待ち受けは、**登録される前に 0 件を返して即座に抜ける**。⚠ **待つ条件は `conclusion` の有無で書く**（`--json conclusion,headSha,event` + `--jq` で対象 SHA の `push` イベントを選び、値が出るまで待つ）
  - **数週間前の run を最新として返すことがある。**同じ瞬間に `--json` で引くと正しい当日のものが出た。⚠⚠ **これを「誰かが push した」と読んで誤報を出した実績がある** —— リモートの状態は `git fetch` + `git log HEAD..origin/<branch>` が正本
  - ⚠ **1 コミットにつき `push` と `pull_request` の 2 行**出る（後者は `skipped`）ので `--limit 3` では足りない。`--event push` で絞る
  - ⚠ 自分の push が**後続の push にキャンセルされる**ことがある（同一 workflow の concurrency）。`cancelled` を「失敗」と読まず、**後続の SHA の run を見る**
- 前回同期時点と比較して新しいリリースがあれば、実装ステータスやリリース計画セクションに反映する
- **1 回で読めない大きさの docs を数える**（#1184）。⚠⚠ **ガードは「増えないこと」しか見ていない。**超過中のファイルは budget を持っているので**緑のまま**で、放っておくと 1 回で読めない状態が永久に続く。**減らす圧力はここでしか掛からない**ので、同期のたびに件数を出す:

  ```sh
  find docs -maxdepth 1 -name '*.md' -exec wc -c {} + | awk '$1 > 60000 && $2 != "total"' | sort -rn
  ```

  出たら報告に件数と最大のファイルを載せる。⚠ **その場で削らない**（同期は定形作業で、節の取捨は判断が要る）。削るのは **`/doc-maintenance` の step 6**。

  ⚠ **capsicum-relay も同じ閾値で数える**（2026-10-06〜）。relay にはガードも CI も無く、開発ガイドが 72.7KB まで育っても誰も合図を出さなかった:

  ```sh
  find ~/repos/capsicum-relay/docs -maxdepth 1 -name '*.md' -exec wc -c {} + | awk '$1 > 60000 && $2 != "total"' | sort -rn
  ```

  ⚠⚠ **2026-09-30 に 0 件になった**（4 件を閾値以下へ落とし、ガードの `_budgets` も空になった）。**0 件なら報告では省いてよい**が、⚠ **この項目自体は畳まない** —— **超過は docs を書くたびに戻りうる**し、budget を持たせたファイルは緑のまま残るので、**減らす圧力はここにしか無い**という構図は変わっていない
- **Flutter のバージョンが基準と合っているかを確認する**（[#836](https://github.com/pooza/capsicum/issues/836)）。端末が 3 つ以上あり、ズレたまま `flutter pub get` すると `pubspec.lock` が端末間で ping-pong するため、**着いた端末で最初に気付けるようにする**のが目的。正本は CI の pin:

  ```sh
  grep -m1 'flutter-version:' .github/workflows/analyze.yml   # 基準（正本）
  flutter --version | head -1                                  # 手元
  ```

  Windows（`grep` 不在）:

  ```powershell
  Select-String -Path .github\workflows\analyze.yml -Pattern 'flutter-version:' | Select-Object -First 1
  flutter --version | Select-Object -First 1
  ```

  ズレていたら同期報告に「この端末は X、基準は Y」と明記し、[dev-environment.md](../../../docs/dev-environment.md) の「基準版に追従する」手順で揃えてから作業に入る。**揃える前に出た `pubspec.lock` の差分はコミットしない**

## 3. Issue・PR の確認

- `gh issue list --state open --limit 100` — open Issue 一覧（**`--limit 100` を必ず指定**。デフォルト 30 件では古い Issue が取得漏れする）
- `gh pr list --state open` — open PR 一覧
- `gh issue list --state closed --limit 10` — 最近クローズされた Issue（前回同期以降の進捗把握）
- マイルストーン未割り当ての open Issue を数える。⚠ **`on-hold` 以外が出たら、その場で `on-hold` か末尾の枠のどちらかに寄せる**（2026-11-17 pooza・規約は `docs/CLAUDE.md`「マイルストーン運用」）。判断が要るものは推奨つきで pooza に聞く。`on-hold` の一覧は件数だけでよい
- **capsicum-relay に対しても同じ 4 つを実行する**（`--repo pooza/capsicum-relay` を付ける）。ステップ 8 の「関連リポジトリの同期確認」でリポジトリの差分を見るのとは別で、**relay の Issue 管理は capsicum 本体と同じ工程として扱う**。詳細は下の「relay を同列に扱う」節

## 4. ユーザーフィードバックの確認（#capsicum タグ + ダイスキー capsicum チャンネル）

- 美食丼の `#capsicum` タグタイムラインを取得: `curl -s "https://mstdn.b-shock.org/api/v1/timelines/tag/capsicum?limit=20"`
- ダイスキーの capsicum チャンネル（delmulin 固有の capsicum 話題、`channelId=ak31f5utjv`、<https://misskey.delmulin.com/channels/ak31f5utjv>）を取得: `curl -s -X POST https://misskey.delmulin.com/api/channels/timeline -H 'Content-Type: application/json' -d '{"channelId":"ak31f5utjv","limit":20}'`
- **capsicum のコミュニティ（`pf.korako.me` の `capsicum`）の新着を、本文まで読む**。⚠⚠ **タグ TL にはコミュニティの投稿が題名とリンクだけで載る**ので、題名を見て済ませると中身を丸ごと落とす（2026-10-06 に、デッキの発案者の要望 5 件を「題名しか載っていない」と報告して取りこぼした）:

  ```sh
  # 一覧（新しい順）。前回同期以降の投稿について、下の 2 本で本文と返信を読む
  curl -s 'https://pf.korako.me/api/alpha/post/list?community_name=capsicum&sort=New&limit=15' \
    | jq -r '.posts[] | "\(.post.published[0:16]) id=\(.post.id) comments=\(.counts.comments) \(.post.title[0:80])"'
  curl -s 'https://pf.korako.me/api/alpha/post?id=<id>' | jq -r '.post_view.post.body'
  curl -s 'https://pf.korako.me/api/alpha/comment/list?post_id=<id>&sort=Old&limit=20' | jq -r '.comments[] | .comment.body'
  ```

  ⚠ **本文に画像があれば開いて見る**（画面写真が要望の中身になっていることがある）。⚠ **箇条書きの要望は 1 行ずつ数える** —— 1 投稿 = 1 件ではない
- バグ報告・機能要望・ユーザーからの質問がないか確認する
- ⚠⚠ **まだ答えていない利用者の質問は、不具合より優先する**（2026-11-03 pooza）。pooza 自身が気付いていないことがある。**返事が付いているか（pooza や `@capsicum` の返信・リアクション）を確かめ**、付いていなければ step 10 の報告の**先頭**に出す。⚠ **調べて答えが分かったら、返信の文案まで用意する**（投稿は pooza の確認を取ってから・本番の fedi へ書き込むため）。⚠⚠ **「急ぎではない」「返さなくても困らない」と添えない**（同日 pooza・厳に禁止）
- 未起票のバグ報告があれば GitHub Issue を起票する（報告元の投稿 URL を記載）
- 好評・感想は報告のみ（Issue 化不要）

## 4-2. Google Play からのメールの確認（警告が解決するまでの期間限定）

2026-12-21 pooza の指示。**「子どもの安全基準」の警告が解決するまで、同期のたびに Gmail を見る**（Gmail のコネクタで読むだけ。コネクタが無い端末では、見られなかったと報告に書く）。

- 検索: `from:google.com ("Google Play" OR "Play Console" OR capsicum) newer_than:7d`
- 前回の同期より後に届いたものは、**要約（snippet）で済ませず本文まで読む**。⚠ 「承認」と書いてあっても、アプリの版のことか警告の解除のことかを読み分ける（12-20 に食い違った）
- 新着の有無と中身を、step 10 の報告の先頭に書く。⚠ 返信は pooza に頼まれたときだけ送る
- これまでの経緯と、もう確認を頼まない画面は進捗メモリにある
- ⚠ **警告が消えたのを pooza が確かめたら、この節を消す**

## 5. マイルストーンの状態確認

- ステップ 3 で取得した全 Issue をマイルストーン別に集計し、件数の変動を把握する
- MEMORY.md のマイルストーン構成（件数）が実態と一致しているか確認し、ズレがあれば更新する
- クローズ済みマイルストーンの残 Issue が 0 であることを確認する
- リリース直後の同期では、open マイルストーンの description が実態と乖離していないかも確認する。GitHub Milestones が正本（CLAUDE.md に複写しない方針）のため、description が空・古い場合は同期内で `gh api -X PATCH repos/pooza/capsicum/milestones/{number} -f description="..."` で整える。最低限、(a) 大更新の単独配置か否か、(b) 主な含有 Issue、(c) 並走条件 を 1〜3 行で書く
- **capsicum-relay の同名マイルストーンにも同じ集計・description 点検を行う**（`repos/pooza/capsicum-relay/milestones`）
- **open マイルストーン全件について、description に `## relay` 節があることを確認する**（2026-08-22 義務化・書式と必須である理由は `docs/milestone-transition.md` §3-2「必須: capsicum 側 description の `## relay` 節」）。**節が無ければその場で足す。**「なし」と書いてある枠は、relay 側に同名枠が実在しないことを API で照合してから通す（`なし` のまま stale 化した実績があり、v1.59 で relay 3 件が進捗報告から丸ごと落ちた）

  ```sh
  # relay 節の有無を一覧で確認
  gh api repos/pooza/capsicum/milestones --jq '.[] | "\(.title)\trelay節=\(if (.description | test("(?m)^## relay")) then "有" else "無" end)"'
  # 実態（relay 側の枠と件数）
  gh api repos/pooza/capsicum-relay/milestones --jq '.[] | "\(.title) open=\(.open_issues) closed=\(.closed_issues)"'
  ```

### relay を同列に扱う

capsicum-relay の Issue・マイルストーンは、**capsicum 本体と同じ工程・同じ粒度**で扱う。relay を「関連リポジトリの同期確認」（ステップ 8）だけで済ませると、リポジトリの git 差分は見えても Issue の消化・残が見えず、リリース時に対応漏れが起きる。

- ステップ 3（Issue・PR）・ステップ 5（マイルストーン集計と description 点検）は **capsicum と relay の両方に対して実行する**
- ステップ 10 の報告では、**relay を末尾に 1 行添える形にしない**。同名マイルストーン（capsicum v1.56 ↔ relay v1.56）の消化 / 残を、本体と同じ見出しレベル・同じ粒度で並記する
- relay 側の残件は「本体のついで」ではなく、そのマイルストーンの完了条件の一部として報告する

（2026-08-11 に pooza から指示。2026-08-13 の同期で 3 度目の指摘を受けたため、メモリだけでなく本手順書に組み込んだ）

## 6. Codex レビューコメントの確認

- 最近マージされた PR（`gh pr list --state merged --limit 5`）を取得。**直近リリース PR（`develop` → `main` の merge）も merged にカウントされる**ため、リリース直後の同期では明示的にリリース PR が含まれていることを確認する（過去に #529 を見落としかけた経緯あり）
- ⚠⚠ **対象は「前回同期以降にマージされた PR」だけ**（#1227）。`--limit 5` をそのまま引くと、**マージが止まっている時期は毎回同じ PR を読み直す**。2026-10-05 の同期では capsicum 2 本 + relay 4 本を読み直し、**うち 5 本は前回以前の同期で返信 + 👍 まで済んでいた**（残り 1 本はコメント 17 本の長文で、その回いちばん出力量が大きかった）。`mergedAt` で切る:

  ```sh
  gh pr list --state merged --limit 10 --json number,mergedAt,title \
    --jq '.[] | select(.mergedAt > "<前回同期の日付>") | "#\(.number) \(.mergedAt[0:16]) \(.title)"'
  ```

  ⚠ **リリース PR の line comment を明示的に数える規約（この節の末尾）は残す。**あちらは「別系統だから取りこぼす」話で、ここで切るのは「同じものを 2 回読む」側。
- 各 PR に対して `gh api repos/pooza/capsicum/pulls/{number}/comments`（line comments）+ `gh api repos/pooza/capsicum/pulls/{number}/reviews`（review 本体）の両方で Codex（`chatgpt-codex-connector[bot]`）のコメントを確認。**line comments と review comments は別 API** で、片方だけ見ると review 本体に書かれた指摘 (P2 レベル等) を取りこぼす
- 各コメントについて以下を判定する:
  1. **未返信** → 指摘内容を確認し、対応が必要か判断。必要なら Issue 起票
  2. **返信済みだがリアクション未付与** → 修正コミットの存在を確認し、+1 リアクションを付与
  3. **返信済み・リアクション済み** → 完了。報告不要
- 判定方法: `gh api repos/pooza/capsicum/pulls/{number}/comments --jq` で全コメントを取得し、Codex コメントの `id` に対する `in_reply_to_id` を持つ返信の有無、および Codex コメントへのリアクション（`reactions`）を確認する。⚠ **返信は line comment の返信ではなく issue comment（`gh api repos/pooza/capsicum/issues/{number}/comments`）として書かれていることが多い**ので、`in_reply_to_id` が空でも「未返信」と即断しない。両方を見る
- ⚠ **リリース PR に付いた Codex の line comment は、リリース前レビューのまとめ Issue に入らない。** レビュー 5 観点のまとめ（#982 / #1012 等）は「レビューを回した結果」の受け皿であって、そのあとに立てるリリース PR へ Codex が付ける指摘は**別系統**。2026-08-23 の同期で、v1.59 のリリース PR #1003 の 3 件が未返信・未起票のまま出荷されていたのを検出した（→ #1014）。**リリース直後の同期では、リリース PR の line comment を明示的に数える**

## 7. Sentry の新規イシュー確認

⚠⚠ **Sentry は [`.claude/scripts/sentry-api.sh`](../../scripts/sentry-api.sh) 経由で叩く（2026-09-17〜）。**調査用トークン（`~/.sentryclirc` の `[auth]`）はスクリプトの中で読み、**画面にもコマンドラインにも出さない**。⚠ **トークンを `awk` 等で読み出してコマンドへ埋める旧手順に戻さない** —— auto モードの分類器が「認証情報の露出」として拒否し、`autoMode.allow` に許可を書いても通らなかった（経緯は [dev-environment.md](../../../docs/dev-environment.md) の「落とし穴」）。⚠ リポジトリ root から相対パスで呼ぶ（`permissions.allow` の `Bash(.claude/scripts/sentry-api.sh *)` に当てるため）

- `.claude/scripts/sentry-api.sh cli issues list -p capsicum` で未解決イシューを確認。新着だけなら `--query 'is:unresolved firstSeen:-3d'`（`issues list` は firstSeen を列に出さない）
- `.claude/scripts/sentry-api.sh cli issues list -p capsicum-relay` も確認（capsicum-relay#10 で 2026-05-28 から計装開始。Phase A 段階では smoke test 起点で、Phase B 以降で APNs/FCM/socket_loop の本格計装が乗る）
- 各イシューの過去コメント（対応経緯）を確認する: `.claude/scripts/sentry-api.sh get /issues/{issue_id}/comments/ | jq -r '.[] | .data.text'`
- 詳細（件数・利用者数）は `get /issues/{issue_id}/`、端末・リリースは `get /issues/{issue_id}/events/latest/ | jq -c '[.tags[] | {(.key): .value}] | add'`、同一利用者かは同じく `.user.id` で見る
- 新規・未解決のイシューがあれば内容を確認し、対応が必要か判断する（対応が必要なら GitHub Issue を起票。capsicum-relay 側のイシューは pooza/capsicum-relay リポに起票）
- 判断結果や対応経緯はコメントとして記録する: `.claude/scripts/sentry-api.sh post /issues/{issue_id}/comments/ '{"text":"コメント内容"}'`
- 調査用トークンが別枠なのは、capsicum ではリポジトリ root の `.sentryclirc` がデプロイ用トークンで占有されているため。スクリプトの `cli` は `SENTRY_AUTH_TOKEN` で調査用を明示するので、cwd に関係なく 403 にならない
- ⚠ Windows でも **Bash ツール（Git Bash）からならスクリプトが動く**（使えないのは PowerShell から）。`--org` の明示と、日本語の JSON を `post` するときの読み替えは [dev-environment-desktop.md](../../../docs/dev-environment-desktop.md) の「定形作業で踏むシェルの差」
- resolved 済みのイシューは報告不要
- **不具合の優先順位は、プリセットの利用者か × 緊急性で決める**（2026-11-01 pooza）。プリセットの利用者かは `preset_user` のタグ（[#1358](https://github.com/pooza/capsicum/issues/1358)）で見る。⚠ タグが出荷されるまでと過去の記録は、host のタグで読む:

  | 緊急性 | 例 | プリセットの利用者 | それ以外 |
  | --- | --- | --- | --- |
  | 高 | 起動できない・データが消える・投稿や通知が届かない | 割り込みで直す（必要ならホットフィックス） | 稼働中の枠に入れる |
  | 中 | 機能の一部が動かない（回避策あり） | 稼働中の枠に入れる | 先の枠に送る |
  | 低 | 表示の崩れ・縮退して成功している・一過性 | 枠に余裕があれば入れる | 起票しない |
  | 不明（タグなし） | 起動直後の例外など | 緊急性だけで判断し、host のタグがあれば併せて見る | 同左 |

  - ⚠ **緊急性は件数で測らない。**何が起きているかで決める
  - ⚠ **利用権の購入者の課金・通知の不具合は「プリセットの利用者」の列で扱う。**`preset_user` は `false` になるので、`relay_entitlement` のタグ（#1358）が `active` / `grace` かも見る。⚠ `unverified` は購入の証拠ではないので数えない
  - ⚠ **古い Mastodon / Misskey でしか起きない不具合は表の外**（対応しない方針のまま）
- ⚠⚠ **pooza の普段遣いがプレリリース版のときは、その release で 1 回引く**（2026-10-05〜・メモリ `project_pooza_daily_driver_on_v20_beta`）。**回帰は新規イシューにならず既存へ積まれる**ことがあり、その場合**新着にも既知 warning の推移にも掛からない**。⚠ **クエリ 1 本で済む**（所要時間を増やさない・#1227）:

  ```sh
  .claude/scripts/sentry-api.sh cli issues list -p capsicum \
    --query 'is:unresolved release:net.shrieker.capsicum@<版>+<ビルド>'
  ```

  ⚠ 見るのは **「基準の一覧に無いものが出ていないか」**と**日次の水準**（基準値はメモリ側）。⚠⚠ **累積の件数では判断しない。**⚠ 内部ベータを配っていない時期はこの項目を飛ばす。

⚠⚠ **「新着」だけ見ると、縮退して成功している記録を永久に見落とす**（2026-10-03 に実際に取りこぼした）。`Push degraded` のように**処理は成功しているが品質が落ちている**記録は level が `warning` で止まり、**件数がどれだけ増えても新着にも error にも出てこない**。そして「意図どおりの degrade」という過去の判定が残っているので、毎回それを読んで通してしまう。**既知の `warning` は件数の推移で見る**:

```sh
# 過去に「起票しない」と判定した warning の、現在の件数と最終発生
.claude/scripts/sentry-api.sh get /issues/{issue_id}/ | jq -r '"count=\(.count) users=\(.userCount) firstSeen=\(.firstSeen[0:16]) lastSeen=\(.lastSeen[0:16])"'
```

⚠ **判定時の件数より一桁増えていたら、判定ごと作り直す**（コメントに当時の件数が残っているので比べられる）。

⚠⚠ **ただし作り直した判定を「累積の件数」で書かない。**`count` は**時間が経てば増える**ので、一桁増えたことは**増勢の証拠にならない**。⚠ **作り直すときは日次の推移を引いて、レートが変わったのかを見る**:

```sh
# 直近 14 日の日次件数（stats は 24h と 30d の 2 つだけ持つ）
.claude/scripts/sentry-api.sh get /issues/{issue_id}/ | jq -r '.stats["30d"][-14:][] | "\(.[0] | strftime("%m-%d")) \(.[1])"'
```

⚠ **2026-10-04 に実際に紛れかけた。**`CAPSICUM-RELAY-3`（APNs のアイドル接続切断）は判定時 `count=3` → 252 件で **84 倍**だったが、日次は 1〜4 件で平らで、4 か月の平均（約 2 件/日）と一致していた ＝ **レートは判定時から変わっていない**。⚠⚠ **格上げ条件は「累積で N 件」ではなく「日次が N 件/日を超える」で書く** —— 累積で書くと、何もしなくても必ず到達する。

⚠⚠ **`contexts` は `events/latest/` か `events/?full=true` でしか取れない**（`events/` の一覧には入らない）ので、実害の大きさを測るときはこちらを使う:

```sh
.claude/scripts/sentry-api.sh get '/issues/{issue_id}/events/?full=true' \
  | jq -r '[.[] | select(.contexts.push != null) | .contexts.push.original_size] | sort'
```

⚠⚠ **同じ現象が複数のイシューに割れていることがある。**メッセージ文面を変えると fingerprint が変わるため、**リリースを境に片方が止まり、もう片方が始まる**。`lastSeen` が止まっているイシューを「収束した」と読む前に、**同じ時期に始まった別のイシューが無いか**を見る（2026-10-03 に `Push oversized degraded (ios)` 311 件と `Push degraded (ios)` 72 件が同一経路だったと判明し、78 件と見ていた規模が **383 件 / 7 週間**になった → [#1215](https://github.com/pooza/capsicum/issues/1215)）。

## 8. 関連リポジトリの同期確認

- **mulukhiya-toot-proxy**: `git -C ~/repos/mulukhiya-toot-proxy fetch origin` + `git -C ~/repos/mulukhiya-toot-proxy log HEAD..origin/develop --oneline` でリモートとの差分を確認（`cd` しない理由は [dev-environment.md](../../../docs/dev-environment.md) の「コマンドの書き方」）。`docs/capsicum-requirements.md` や `docs/api.md` に変更があれば capsicum 側への影響を判断
- **chubo2**: `git -C ~/repos/chubo2 fetch origin` + `git -C ~/repos/chubo2 log HEAD..origin/main --oneline` で差分を確認。`docs/infra-note.md` に変更があれば MEMORY.md のインフラセクションに反映が必要か判断

  ⚠ **chubo2 の差分確認はステップ 1 で先に済ませている**（#1227・infra-note を全文読むかの判定に要るため）。ここでは結果を使うだけでよい。
- **capsicum-relay**: `git -C ~/repos/capsicum-relay fetch origin` + `git -C ~/repos/capsicum-relay log HEAD..origin/main --oneline` で差分を確認。Issue / PR は `gh issue list --repo pooza/capsicum-relay --state open --limit 30` / `gh pr list --repo pooza/capsicum-relay --state open` で確認（dependabot PR + security alert もここで拾う、`gh api repos/pooza/capsicum-relay/dependabot/alerts --jq '.[] | select(.state == "open") | "\(.security_advisory.severity) \(.dependency.package.name) fix=\(.security_vulnerability.first_patched_version.identifier)"'`）。リレーサーバーのデプロイ管理は Claude 担当（**接続先ホスト・SSH ユーザー・逐語のコマンド列は chubo2 `docs/infra-servers.md` の capsicum-relay 本番 / ステージングの節が正本**・private。委任の範囲と作業上の注意はメモリ `feedback_capsicum_relay_deploy_delegation`。⚠ 公開リポジトリなのでここには書かない）、main 進行がありサーバー側の HEAD が遅れていたら SSH デプロイ（pull → 依存更新 → サービス再起動 → `/health` 確認）まで一連で実行。**稼働中の SHA は SSH せずに `/health` で分かる**（relay#37、v1.57 で出荷）ので、デプロイ要否の判定はこれ 1 回で済ませる:

  ```sh
  curl -s https://st.relay.capsicum.shrieker.net/health | jq -r .revision   # ステージング
  curl -s https://relay.capsicum.shrieker.net/health | jq -r .revision      # 本番
  ```

  ⚠ 返るのは**稼働中プロセス**の revision なので、docs / テストだけの commit を main へ入れた回は**意図的に遅れる**（本番再起動は in-memory の `/metrics` counter をゼロに戻すため、サーバー挙動が変わらない commit で再起動しない）。不一致を見つけたら `git log <revision>..origin/main` で中身を見て、コードに触っていなければデプロイ不要と判断する。

  ⚠⚠ **デプロイは必ずステージングを先に通し、本番はその後**（2026-09-13 pooza 指示）。**両方の `/health` を並べて見るのは、本番だけが先に進んでいる逆転を検出するため。**2026-09-13 の同期で、relay#54 が **本番 `a9b8e90` / ステージング `b9ce14c`** という逆転のまま出ていたのを見つけた（ステージングが一度も新コードを踏んでいない）。

  | 順 | 環境 | 確認 |
  | --- | --- | --- |
  | 1 | ステージング | `curl -s https://st.relay.capsicum.shrieker.net/health` の revision が origin/main と一致し、`status` が ok |
  | 2 | 本番 | 同上を本番 URL で |

  ⚠ **ステージングで確かめてから本番へ進む。**手順（pull → 依存更新 → サービス再起動 → `/health`）は 2 台とも同じ（逐語は chubo2 側）。⚠ **変更系と確認系を同じ ssh セッションに混ぜない**（本番を意図せず再起動した事故がある）。⚠ **ステージングは購読数が小さく `supporters` が 0** なので、`/health` の数値が本番と違っても異常ではない。
- **新しい Ruby を検出したら、relay の版を合わせる**（2026-10-24 pooza 指示）。⚠⚠ **relay は ginseng の gem を使っていないので（ginseng-style は rubocop の設定だけ）、ginseng 側から来る「新しい Ruby が出た」というお知らせが届かない。**他のリポジトリより取り残されやすく、**拾えるのはここだけ**:

  ```sh
  gh api repos/ruby/ruby/releases/latest --jq '.tag_name, .published_at'   # 最新の安定版（v4.0.9 の形）
  git -C ~/repos/capsicum-relay show origin/develop:.ruby-version          # relay の版
  git show origin/develop:.ruby-version                                     # capsicum の版（#1376）
  ```

  - ⚠ **capsicum の `.ruby-version` も同じ版と比べる**（#1376・2026-11-22〜）。fastlane / CocoaPods をリポジトリで固定したので、capsicum も追従の対象になった。違えば報告に載せ、上げ方は [dev-environment.md](../../../docs/dev-environment.md) の「Ruby の版」（`.ruby-version` を書き換えて `bundle install`・Mac で）。⚠ 起票はしない（作業は数分で、relay と違って本番の機が無い）。急ぐかの判断は relay と同じ（リリースノートを読み、道具の経路に効くか）
  - 版が違えば、relay に版上げの Issue があるかを見る: `gh issue list --repo pooza/capsicum-relay --state open --search 'Ruby in:title'`
  - ⚠⚠ **無ければその場で起票する。**書式は relay#98 / relay#108（やること・前提・手順の 3 節）。稼働中の relay の枠に載せ、**同じ作業で capsicum 側 description の `## relay` 節も直す**（step 5）
  - ⚠ 起票の前に、**ステージング・本番の両機の rbenv に新しい版が入っているか**を読み取りで確かめ、前提の節に書く（入れるのは chubo2 側の作業・接続先は chubo2 の `docs/infra-servers.md`）。入っていなければ「chubo2 側が先」と書く
  - ⚠⚠ **すぐ作業するかは、直前の版からの差分で決める**（2026-10-24 pooza）。リリースノート（`gh api repos/ruby/ruby/releases --jq '.[] | select(.tag_name=="vX.Y.Z") | .body'`）を読み、**修正が relay の通る経路に効くか**を確かめて Issue のコメントに書く。例: 4.0.9 は「巨大な正規表現のコンパイル」の修正で、relay は外部入力から正規表現を組み立てないので急がない（relay#108）
  - ⚠ **急ぐと判断しない限り、起票までで止める。**版上げに着手するのは言われてから
- **relay の依存が古くなっていないかを見る**（2026-11-13 pooza 指示「relay は ginseng-style や Ruby の追従等もあるので、古いものがないか、時々様子をみてほしい」）。⚠⚠ **relay には依存を上げる契機が無い**（CI も ginseng の版上げの波も来ない）。2026-11-13 に初めて引いたら、**ginseng-style が約 3 か月・124 コミット遅れ**、ほかに 7 本（sentry-ruby / json はメジャー）が古かった（→ relay#113）。⚠ **ginseng-style は git の main 参照なので、lock の revision は手で上げないと進まない**:

  ```sh
  (cd ~/repos/capsicum-relay && bundle outdated --only-explicit)   # ⚠ 古いものがあると exit 1（失敗ではない）
  gh api repos/pooza/capsicum-relay/dependabot/alerts --jq '[.[] | select(.state == "open")] | length'
  ```

  - **追従の Issue（`gh issue list --repo pooza/capsicum-relay --state open --search '依存の追従 in:title'`）が open なら、件数の増減だけ報告する**（毎回起票し直さない）
  - 無くて古いものがあれば、**ginseng-style が動いている / メジャーが出た / セキュリティのアラートがある**のどれかで起票する。パッチだけの差なら報告に留め、次に relay を触る回にまとめる
  - ⚠ **セキュリティのアラートは別の Issue にする**（relay#111 の形・経路に乗るかをコードで確かめて書く）。⚠ dependabot の PR は main 向きなので、そのままマージせず develop 経由で入れる
- **Mastodon / Misskey の現行バージョン確認**: 自前サーバーのソフトウェアは pooza フォークがリリース追従しているため、ローカルの fork を pull すれば現行バージョンを正確に確認できる（推測しない）。
  - Mastodon: `git -C ~/repos/mastodon pull --ff-only` → `lib/mastodon/version.rb` の major/minor/patch（または `git -C ~/repos/mastodon tag --sort=-creatordate | head` で `vX.Y.Z-bshockdon`）
  - Misskey: `git -C ~/repos/misskey pull --ff-only` → `package.json` の `version`（`jq -r .version ~/repos/misskey/package.json`）
  - **Akkoma: `git -C ~/repos/akkoma pull --ff-only`**（2026-11-28 pooza）。⚠ こちらは**フォークではなく上流**（`akkoma.dev/AkkomaGang/akkoma` の `develop` を `--depth 1` でクローン）で、自前サーバーの版ではない。**挙動を確かめるときに grep で読むための写し**なので、版の報告は要らない（pull できたかだけ見る）。⚠ akkoma.dev は自動取得を弾くので、Web で読もうとせずここを読む
  - ⚠⚠ **Mastodon の上流のプレリリース（beta / RC）も見る**（2026-10-28 pooza）。フォークが追うのは正式リリースだけなので、**RC はフォークのタグに出てこない**:

    ```sh
    gh api 'repos/mastodon/mastodon/releases?per_page=5' --jq '.[] | select(.prerelease) | "\(.tag_name) \(.published_at[0:10])"'
    ```

    - **5.0 の RC が出ていたら、その同期のうちに報告し、5.0 待ちの Issue（`gh issue list --search 'Mastodon 5.0 in:title'`）をその時点の稼働枠へ引き取る提案をする**。pooza は「RC が出たらなるべく早くやりたい」。⚠ 上流が遅れるあいだは、枠の移行のたびに送り続けてよい（待つのは先方の都合）
    - ⚠ **用語の追従（#1373）だけは起点が違う**（2026-11-17 pooza）。RC では引き取らず、**5.0 の正式リリースの後なるべく早く**、その時点で確定している訳語だけを当てる。RC の段階では `ja.json` の訳の付き方を測って #1373 に記録するだけ
    - ⚠ **5.0 の残りの用語（#1435・`on-hold`）は、上流に新しい正式版のタグが出た回だけ測る**（2026-12-09 pooza）。測り方と読み分けは #1435 の本文。**main の変化は判断に使わない**（正式版のタグに入るまでは当てない・12-07 の判断）ので、タグが出ていない回は測らない。⚠ 正式版の有無は `gh api 'repos/mastodon/mastodon/releases?per_page=5' --jq '.[] | select(.prerelease | not) | "\(.tag_name) \(.published_at[0:10])"'` で見る。⚠ 閉じる条件を満たしたら、そのとき稼働中の枠へ引き取る
    - beta は報告だけでよい（フィールド名が RC で変わりうる）
  - 前回同期からメジャー/マイナーが上がっていれば、API 変更トリアージ（`docs/mastodon-capsicum-api-watch.md` / `docs/misskey-capsicum-api-watch.md`）の要否を判断し、メモリの「対応方針」系（例 `project_mastodon_46_posture`）の版表記を更新する

## 9. MEMORY.md の更新

- 上記で検出した差分（Issue 状態、マイルストーン件数のズレ、リリース情報等）を反映
- ⚠⚠ **進捗メモリは「現在地」節を上書きするだけにする。日付の節を足さない。**件数・残 Issue・稼働 SHA は GitHub と `/health` が正本なので**書き写さない**（`docs/doc-maintenance.md`「メモリは status を持たない」）。⚠ 同期のたびに「今回の現在地」を節ごと足した結果、進捗メモリは 9-29 / 10-01 / 10-06 と **3 回 60KB 前後まで膨らんで畳み直した**。経過を残したいときは Issue のコメントかマイルストーンの description（step 5）へ書く
- **メモリのサイズを数える**（#1227）。⚠⚠ **1 回で読める上限は約 63.7KB。**2026-10-05 の同期は `project_v20_progress.md` が 63,472 バイトまで来ていたため、**同期分を書いた時点で超過し、その場で畳む判断作業が発生した**。⚠ 末尾のスラッシュを省くと symlink を辿らない（メモリディレクトリは symlink）:

  ```sh
  find ~/.claude/projects/-Volumes-extdata-repos-capsicum/memory/ -maxdepth 1 -name '*.md' \
    -exec wc -c {} + | awk '$1 > 55000 && $2 != "total"' | sort -rn
  ```

  - 出たらファイル名とバイト数を報告に載せる
  - ⚠ **その場で畳まない**（docs と同じ線。削るのは `/doc-maintenance` 側）
  - ⚠⚠ **ただし同期分を書き足して超過するなら、超過させない範囲で削るのは可。**読めなくなると次のセッションが始まらない

⚠⚠ **docs を書き換えたら push 前にガードのテストを通す**（`docs/CLAUDE.md`「docs / skills を触った回は、ガードのテストも通す」）。同期は **docs を触る定形作業**なので、ここで踏みやすい:

```bash
(cd packages/capsicum && flutter test test/docs_convention_guard_test.dart)
```

⚠ `dart format` / `dart analyze` は Markdown を見ない。⚠⚠ **CI は赤になるが、次の push に追い越されると `cancelled` になって表に出ない**（2026-10-03 に `b95ac00b` で実際に起きた）。

## 10. 同期結果の報告

- ⚠⚠ **報告の先頭は「pooza の対応が要るもの」**（2026-11-03）。1 位は**まだ答えていない利用者の質問**（step 4・文案つき）、続いて割り込みで直す不具合。⚠ 判断と記録まで済ませたものはここに入れない。0 件なら「対応が要るものはなし」と 1 行書く
- 現在のブランチ・状態、前回以降にクローズされた Issue、マイルストーン別の残件数、未割り当て Issue 一覧、Sentry 新着イベント、Mastodon / Misskey の現行バージョン、**1 回で読めない docs の件数**（#1184・0 件なら省略してよい）、各確認項目の結果をまとめて報告する
- **capsicum と capsicum-relay の稼働中マイルストーンを、同じ見出しレベル・同じ粒度で並記する**（「relay を同列に扱う」節を参照）。relay の残件を末尾の 1 行に圧縮しない
- **`verification-pending` の件数と内訳を必ず載せる**（2026-10-01 新設・規約は `docs/CLAUDE.md`「運用ルール」）。**「実装は済んでいて動作確認だけが残っている」Issue** で、pooza が**手が空いたときにまとめて消化する**ための枠:

  ```sh
  # ⚠⚠ `gh issue list --label` は検索インデックス経由で数十秒遅れる。REST を使う
  gh api 'repos/pooza/capsicum/issues?labels=verification-pending&state=open&per_page=50' \
    --jq '.[] | select(.pull_request == null) | "#\(.number)\t[\([.labels[].name] | join(","))]\t\(.title)"'
  ```

  ⚠ **端末ラベル（`Windows` / `Linux`）の有無で並べ替えて出す** —— 付いていなければ**手元の Mac で見られる**、付いていればその実機が要る。⚠ **0 件でもその旨を 1 行書く**（「数え忘れ」と「本当に 0」を区別するため）。
- **`observing` の Issue は、毎回その場で測って報告する**（2026-10-18 新設・capsicum / relay 両方・規約は `docs/CLAUDE.md`「運用ルール」）。測り方は各 Issue の本文かコメントに書いてある。条件を満たしていたら、値を添えて close する。⚠ **報告では作業の残件と分けて書く**（「v2.4 の relay は作業 0 件・観察 3 件」の形）:

  ```sh
  gh api 'repos/pooza/capsicum/issues?labels=observing&state=open&per_page=50' --jq '.[] | select(.pull_request == null) | "#\(.number) \(.milestone.title // "-") \(.title)"'
  gh api 'repos/pooza/capsicum-relay/issues?labels=observing&state=open&per_page=50' --jq '.[] | select(.pull_request == null) | "relay#\(.number) \(.milestone.title // "-") \(.title)"'
  ```

- ⚠⚠ **実装済みなのに `verification-pending` が付いていない Issue を見つけたら、その場で付ける。**同期は Issue の状態を実測する唯一の定期作業なので、**ここで拾わないと札が腐る**。判定は「末尾のコメントが実装完了を報告していて、close されていない」。⚠ **検証困難なもの（race / fork 依存 / 再現条件が薄い）には付けない**（`docs/CLAUDE.md` の基準）。
- ⚠ **今回の所要の内訳を書く**（#1228）。**定形ぶんと、今回だけの作業を分けて書く**（「定形 + Sentry の母数の作り直し 1 件 + メモリの畳み 1 件」の形）。⚠ 進捗が 0 件の回は、これが無いと「時間をかけて変化なし」に見える。
