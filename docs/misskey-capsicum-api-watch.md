# Misskey API watch（capsicum 影響トリアージ）

Misskey の新バージョンで **capsicum（クライアント）に対応が必要な API 変化**を切り分ける運用。Mastodon 版（[mastodon-capsicum-api-watch.md](mastodon-capsicum-api-watch.md)）の Misskey 版にあたる。

## なぜこの文書があるか

リリースノートでは client 影響が見えにくいので、capsicum の実接続先である **ダイスキーのフォーク（`pooza/misskey`・`daisskey` ブランチ）の API コードを直接 diff** して機械抽出する。Misskey は API 契約が自動生成されているため、Mastodon より抽出が楽。

## 抽出方法

```bash
cd ~/repos/misskey
git fetch origin --quiet
OLD=<前回トリアージで記録した daisskey SHA>; NEW=daisskey

# ① 集約 API 契約（entity フィールド + endpoint + リクエスト/レスポンスの形）
# ⚠⚠ types.ts を外さない。2026.10.0 の sw/unregister（必須パラメータ追加）は
#     entities.ts / endpoint.ts に 1 行も出ず、types.ts にしか出なかった（#1201）
git diff $OLD..$NEW -- packages/misskey-js/src/autogen/entities.ts packages/misskey-js/src/autogen/endpoint.ts packages/misskey-js/src/autogen/types.ts

# ①の裏取り: required / requireCredential / limit が動いた endpoint を直に数える
# （types.ts は「429 が増えた」までは出すが、どの endpoint が rate limit を得たかは出ない）
git diff --unified=0 $OLD..$NEW -- packages/backend/src/server/api/endpoints/ \
  | awk '/^\+\+\+ b\//{f=$2} /^\+\trequired: |^\+\tlimit: \{|^\+\trequireCredential: |^\+\tkind: /{print f" :: "$0}'

# ② 裏取り: entity packed schema / 新規エンドポイント
git diff --stat $OLD..$NEW -- packages/backend/src/models/json-schema/
git diff --name-status --diff-filter=A $OLD..$NEW -- packages/backend/src/server/api/endpoints/

# ③ AiScript のバージョンが動いたか（#830 Flash のトリガー）
git diff $OLD..$NEW -- packages/frontend/package.json | grep -i aiscript

# ④ WebUI の画面が増えたか（2026-10-02 追加・下の「WebUI 基準の母数」節）
git diff $OLD..$NEW -- packages/frontend/src/router.definition.ts
```

各項目を **none（server/web/連合内部・無関係）/ passive（probing で自動 degrade・対応不要）/ actionable（対応候補）** の3段で判定。capsicum の Misskey 連携は probing ベースなので passive 比率が高め。

### none の書き分け（2026-10-02 に 1 件落とした）

⚠⚠ **`none` は「server / web / admin 専用・連合内部」の意味で使う。「capsicum が呼んでいない」を理由に `none` と書かないこと。**

この表は「**その版で何が変わったか**」を見るものなので、**前からある経路を capsicum が呼んでいないかどうかは、この表の管轄ではない**。それは棚卸し（[api-gap-inventory.md](api-gap-inventory.md) / [webui-gap-inventory.md](webui-gap-inventory.md)）の管轄で、⚠ **あちらでは「呼んでいない」は落とす理由ではなく見る理由**。

⚠ **実際に落ちた**: 下の 2026.10.0 の節が **`notes/thread-muting/create` を「none（capsicum 無関係・呼んでいない）」** と書いたため、**両 SNS にあるスレッド（会話）のミュートが棚卸しの母数から外れていた**（2026-10-02 に [#1208](https://github.com/pooza/capsicum/issues/1208) として起票・経緯は [api-gap-inventory.md](api-gap-inventory.md) §13-7）。

→ **呼んでいない経路が差分に出たら `passive` でも `none` でもなく、「棚卸しの母数（未使用）」として別に書き出す。**

### WebUI 基準の母数も見る（2026-10-02 追加）

⚠⚠ **API の diff だけでは、WebUI に増えた画面を取りこぼす。**既存 API の組み合わせで画面を作った場合、`autogen/` も `json-schema/` も 1 行も動かない。

⚠ [#991](https://github.com/pooza/capsicum/issues/991) の棚卸しは **`packages/frontend/src/router.definition.ts` のルート定義（145 ルート）を母数**にして、API 基準（[#993](https://github.com/pooza/capsicum/issues/993)）では出なかったものを見つけた。**母数の取り方が違うと別のものが見える**ので、版追従でも両方を見る。

⚠ **落とす基準は棚卸しと同じ**（`admin/*` / 設定 / 認証 / ゲーム / 開発者向けは母数外）。[webui-gap-inventory.md](webui-gap-inventory.md) §2 が正本。

## Flash / AiScript の互換確認（#830）

**①② の API 契約 diff では AiScript の変化を検知できない。** AiScript は API 契約ではないため、`@syuilo/aiscript` が上がって新構文が入っても `autogen/entities.ts` も `endpoint.ts` も 1 行も動かない。capsicum は Flash をネイティブ実行する（評価器は [pooza/aiscript-dart](https://github.com/pooza/aiscript-dart) フォーク）ので、ここは別途、実測で埋める。

```sh
cd ~/repos/capsicum/packages/capsicum
dart run tool/flash_compat_check.dart
```

プリセットサーバーの Flash を取得し、**capsicum が本番で使う `FlashRuntime` そのもの**でパース・実行する。失敗は実際のユーザーが見るのと同じ文言で出る:

| 出力 | 意味と対応 |
| --- | --- |
| この Play を読み込めませんでした | パース失敗。AiScript の言語側が前進した → フォークの追従が必要 |
| この Play が使う機能に capsicum が未対応です | `Ui:` / `Mk:` のバインディング層に実装を足す（未実装の識別子が併記される） |
| この Play の実行でエラーが起きました | 評価器の非互換か、ホスト供給変数の不足。個別に調査 |

最後に、実際に描画されたコンポーネント種別が出る。バインディング層のスコープ確認に使う。

**ハーネスに `Ui:` のスタブを書かないこと。** 本番の `FlashRuntime` と二重管理になり、片方だけ直したときに互換確認が嘘をつく。そのために `FlashRuntime` は Flutter に依存させず、素の `dart run` から駆動できるようにしてある。

**上の ③ で `@syuilo/aiscript` のバージョンが動いていたら、必ずこれを回す。** 動いていなくても、フォークの ref を上げたときは回す。

### スコープ（意図的な限定）

- **プリセットサーバー以外の Flash は対象外。** capsicum が動作を保証するのはプリセットサーバーの利用者に対してであり、未知のサーバーの Flash まで互換性を追う意図はない
- **母数は各サーバーの featured Flash のみ。** 全 Flash を列挙できる未認証 API が存在しない（`/api/flash/my` は認証必須、`/api/flash/search` はクエリ必須）ため。「6/6 pass」は「featured が全部通った」の意であって網羅ではない
- 検体の取得元は `tool/flash_compat_check.dart` の `_hosts`。**プリセットに Misskey サーバーが増えたらここにも足す**（`lib/src/preset_servers.dart` が正本）

### 互換性の基準（何を保証し、何を保証しないか）

**「本家 WebUI と厳密に同じ動作」は要件として追わない。** capsicum の評価器は **AiScript 0.16 世代**で、本家現行の 1.2.x に追いついていないため、厳密一致は原理的に達成できない。目標は **capsicum 単体で Play が正常に動くこと**（結果として WebUI と概ね同じように振る舞うと言える水準）に置く。

この前提で、ハーネスが「通った」と言っているのは以下の意味になる:

- **保証する = 完走すること。** ハーネスは実行が完走したかを見る。これは弱点ではなく**意図した検証範囲**である
- **保証しない = 出力が本家と一致すること。** 1.0 では**演算子の優先順位が変更**されており、0.16 で評価すると*エラーにならずに答えだけ変わる*ケースがありうる。ここは基準外として諦める（下の gate で silent 化だけは防いでいる）
- 逆方向は安全。0.16 は 1.0 で禁止された「配列の空白区切り」等を許容するため、旧構文の Flash も動く

**1.x 構文のパース失敗は、厳密には上の基準から外れる。** 1.x で追加された構文（`while` / `do-while`、`match` の `case` / `default`、`num#to_hex` 等）を使う Flash は「この Play を読み込めませんでした」として顕在化し、capsicum 単体で正常動作していない状態にあたる。ただし **現状は許容する**（2026-08-01 判断）— このメッセージは既にユーザーへ提示済みであり、かつ「読めなかった」という情報として無意味ではないため。silent に嘘の結果を出すより望ましい。

**基準の見直しトリガーは `aiscript-dart` が最新 AiScript に追従したとき。** ただし upstream の [LeadRDRK/aiscript-dart](https://github.com/LeadRDRK/aiscript-dart) は **最終コミットが 2023-09-22**（v0.6.0 / `Core:v` 0.16.0）で以後停止しており、追従の見込みは薄い（2026-08-01 確認）。自前で 0.16 → 1.2 を埋めるのは評価器の作り直しに近い規模になるため、当面は下の gate を維持する運用とする。

**silent 差異への gate（#881, v1.52）**: 上記「優先順位変化で silent に別結果」を踏まないよう、Play 実行前に**宣言 AiScript バージョンを見て gate する**。スクリプト先頭の `/// @<version>` 注釈（`Parser.getLangVersion`）が **1.0.0 以上**なら、本家の legacy/modern 振り分け（本家は 1.0.0 未満・宣言なしを legacy 実行系に回す）に倣って capsicum は評価せず「ブラウザで開く」へ degrade する（`FlashRuntime.isScriptLangUnsupported` → `flash_view_screen.dart` の `_start`）。宣言なし・0.x・解釈不能な書式は従来どおり 0.16 相当で実行する（正当な旧 Play を誤ってブロックしない）。degrade は仕様どおりの分岐であり失敗ではないので Sentry には流さない。featured 6/6 は現状 1.0.0 未満のため実際には踏まない見込み。

### トリアージ履歴への記録

各回のトリアージで、daisskey SHA に加えて **確認時点の `@syuilo/aiscript` バージョン**と**ハーネスの結果**を記録する（`harness-verified-versions.yaml` の作法にならい、専用の cron は持たずセッション同期に組み込む）。

## アンカーの取り方（Mastodon との重要な差）

Mastodon は 4.5→4.6 の **GA タグ**が明快な節目だが、Misskey は:

- 「`X.0-alpha.0` へ Bump」commit が**そのマイナーの“終点”**（feature が出揃ってからリリース切り出し時に打つ）。しかも alpha/beta が多段。
- → **バージョン bump commit をアンカーにすると境界が曖昧**。

このため **「前回トリアージした時点の daisskey commit SHA」を本ファイルに記録し、次回は `記録SHA..daisskey` で差分する**。頻度はマイナー（月次）ごとを目安にしつつ、境界はこの SHA で管理する。

### 本番適用の間合い（triage を焦らない根拠）

daisskey（ダイスキー本番のフォーク本体）への**本番適用**は、**Misskey リリースの安定性を用心して、リリースの 2〜3 日後や直近の週末に上げることが多い**（最近は安定しているが慣習として）。**これは準備不足による遅れではなく、あえて本番投入を遅らせる運用判断**である点に注意。**準備（ステージング適用）はむしろ早く回しており、その気なら当日適用も可能**。

そのため beta は本番より先に手元へ来ている。ステージング適用中の beta は **`origin/merge/<version>-beta.N`** ブランチとして fetch できる（例: `origin/merge/2026.7.0-beta.1`）。**API 契約の diff（①②）は本番昇格を待たずにこの ref から前倒しで回せる**（`<記録SHA>..origin/merge/<version>-beta.N`）。前倒しトリアージの狙いは、Mastodon 同様「本番昇格より前に actionable な API 変更を潰しておく」こと。

一方 **Flash 互換ハーネスは preset の本番サーバーを叩く**ため、beta の Flash 挙動まではカバーしない。ハーネスは daisskey 昇格後に回すのが確実。

**ステージング（`st2.misskey.delmulin.com`）に Play を置いてもハーネスの前倒しにはならない**（2026-08-01 確認）。理由は 2 段階ある。

1. **現状は検体ゼロ。** API 自体には到達でき `api/meta` はステージング側の新バージョンを返すが、連合隔離でコンテンツを持たないため `api/flash/featured` が 0 件になる。しかも featured の条件は `likedCount > 0` かつ `visibility = public`（`FlashService.featured`）なので、Play を複製するだけでは載らず**いいねを 1 つ以上つける**必要がある。
2. **仮に複製しても結果が変わらない。** ハーネスが検証しているのは **Play スクリプトそのもの**であって、サーバーのバージョンではない。取得した AiScript をローカルの `FlashRuntime` で実行するだけで、サーバー側の実行系は一切関与しない。ステージングに本番と同じ Play を置けば、**本番で回したのと同じ結果が出るだけ**である。

したがってステージングで前倒しできるのは **API 契約の diff（①②）まで**。**③ で `@syuilo/aiscript` の据え置きを確認できていれば、ハーネスは本番昇格の前後どちらで回しても同じ**と考えてよい。

サーバーの AiScript が上がったときに動くのも、評価器そのものではなく **gate の側**である。上がった結果として新構文の Play が新規に書かれても、`/// @1.0.0` 以上を宣言していれば gate がブラウザへ逃がすため、capsicum 単体としては正常動作のままになる（[互換性の基準](#互換性の基準何を保証し何を保証しないか)）。**追従の圧力は「評価器を最新に上げること」ではなく「gate が正しく効くこと」に掛かる**。

ただしステージングに検体を固定する運用には別の価値がある — 本番の featured は**いいね数の変動で入れ替わりうる**ため、下の「Flash 互換 baseline」に書いたとおり pre-1.0 構文の検体が静かに消えることがある。これを防ぎたい場合は、ステージングではなく**ハーネス側に flash ID の直接指定経路を足す**方が確実（`flash/show` は `requireCredential: false` なので未認証で引ける）。

ノード名とホスト名の対応は infra-note（`~/repos/chubo2/docs/infra-note.md`）が正本。Play の動作保証範囲はプリセットの Misskey 2 サーバー（ダイスキー / きゅあすきー）。

判定の既定は保守的に **daisskey（本番）を diff の相手**とし、triage が due になるのは daisskey が動いたとき。前倒しは「やる価値がある版のとき」に beta ref で任意に実施する。

対して **Mastodon（美食丼ほか）はリリース当日〜遅くとも翌日に本番適用**する運用（[project_mastodon_46_posture] メモリの「pooza は本番をリリース日に必ずデプロイする」に対応）。Mastodon は本番投入そのものが早い／Misskey は準備は早いが本番投入を用心して遅らせる、という**運用スタイルの差**であって、どちらも「本家 GA より前に互換の目星をつけておける」点は共通。

## トリアージ履歴

### 前倒し: 上流タグ `2026.12.0..2026.12.1`（2026-12-27 記録）

⚠ **fork（`daisskey`）が 2026.12.1 を取り込む前の前倒し**で、上流のタグどうしで差分した（90 commits・セキュリティの修正を含む）。`daisskey` は `4abf11ca2e`（2026.12.0+0）のまま。ダイスキー本番・ステージングとも **2026.12.0+0**、きゅあすきーは **2026.9.1**（いずれも `/api/meta` で実測）。

✅ **capsicum の修正は不要。** 🔴 **モロヘイヤに 1 件ある**（プッシュ通知・下記）。

- 🔴 **actionable（モロヘイヤ側）**: プッシュの購読のキャッシュのキーが `userSwSubscriptions` から `userSwSubscriptions:v2` へ変わった。モロヘイヤは登録・解除のあとに旧キーを消しているので、無言で空振りする。新しく登録した端末や宛先が変わった端末に、最大で約 1 時間プッシュが届かない → [mulukhiya-toot-proxy#4988](https://github.com/pooza/mulukhiya-toot-proxy/issues/4988)。**ダイスキーを上げる前に入れておく。**コードを読んでの結論で、実機では未再現。⚠ **API の diff（①②）には 1 行も出ない** —— モロヘイヤが Misskey の DB / Redis を直接触る箇所（`sw_subscription` と `kvcache:*`）は、`PushNotificationService.ts` の差分を別に見る
- **passive（対応不要を実測）**: `drive/files/create` は、トークンをフォームで送るとき `i` を `file` より前に置くことが必須になった。capsicum は Map に `file` を先に書いているが、dio の `FormData` はフィールドを全部書いてからファイルを書くので `i` が先に出る。モロヘイヤの中継も `i` が先で `file` が最後。どちらも送信するバイト列で確かめた
- **passive**: `notes/drafts/create` / `update` / `delete` の権限が `write:account` から `write:notes` になった。capsicum は両方を要求している
- **passive**: `antennas/create` / `update` に上限が入った（「または」100 行・「かつ」16 語・1 語 128 文字・ユーザー 1,000 件）。超えると汎用の「保存に失敗しました」になる
- **passive**: `channels/create` / `update` の `color` がカラーコードだけになった。capsicum は `color` を送らない
- **passive**: `users/show` の `userIds` が 100 件まで。capsicum は `userIds` で引いていない
- **passive**: ハードワードミュートに合致したノートが通知されなくなった / 承認済みのフォローリクエストの通知が再び出なくなった / リノート先の詳細を含める深さが 2 段までになった（3 段目は返信先と同じ簡略な形）
- **passive（ストリーミング）**: トークンの失効・凍結・削除で、サーバーが接続を 1008 で閉じるようになった。`admin` / `queueStats` / `serverStats` はモデレーター以上だけになった（capsicum は購読していない）
- **none**: `sw/register` の 1 分 10 回の制限と 1 人 32 件までの購読（`secure: true` で外部アプリからは呼べず、モロヘイヤは行を直接書く。配信側では新しい 32 件に絞られる）/ `email-address/available` の廃止 / `drive/files/attached-chat-messages` の権限 / OAuth の認可画面の制限（capsicum は MiAuth）/ 2FA / メール / エンドポイントの遅延初期化
- ④ の `router.definition.ts` は不変
- **③ `@syuilo/aiscript` が 1.2.1 から 1.3.0 に上がった**。Flash 互換ハーネスは **6 / 6 pass**（ダイスキー 4・きゅあすきー 2）。⚠ ハーネスが見るのは Play の側なので、1.3.0 の新構文は確かめていない。`/// @1.0.0` 以上を宣言した Play は従来どおり gate がブラウザへ逃がす
- ⚠ **フォークの取り込み**: `git merge-tree` の衝突は、フォークが消した CI 定義 6 件と `package.json` だけで、毎回と同じ種類
- ⚠ **サーバーの運用側**: Node.js の最低版が 24.24.0 / 26.15.1 に上がった（chubo2 の管轄）

→ `daisskey` に入ったら、次の baseline をその SHA にする。

### baseline: `4abf11ca2e`（**2026.12.0**、2026-12-18 記録）

上流タグ `2026.11.1..2026.12.0` で差分した。`daisskey` は 12-14 に 2026.12.0 を取り込み済み（`4abf11ca2e`）。ダイスキー本番は **2026.12.0+0**、きゅあすきーは **2026.9.1**（いずれも `/api/meta` で実測）。

- ① `autogen/`・② `models/json-schema/`・新規 / 削除 endpoint・endpoint の `required` / `limit` / `requireCredential` / `kind` はいずれも 0 件
- **passive（ストリーミング・misskey-dev/misskey#18215）**: フォロワー限定のノートの更新を、フォロワーでなくてもメンション先・返信先には配信する。受け取る形は変わらない
- **none（ストリーミング・#18235）**: Redis から受けたイベントを、購読している接続にだけ配る内部の効率化
- **③ `@syuilo/aiscript` は 1.2.1 で据え置き**
- **none（フォーク・pooza/misskey#462）**: `defaultTag.append` を機能ごと外した。本番は元から `append: false` で、タグはモロヘイヤが付けている
- 🟡 **actionable（フォーク・pooza/misskey#467・11-19 に入っていたが 11-26 の回で見ていなかった）**: サーバーが指定した自動フォローのアカウントは、フォロー解除が `CANNOT_UNFOLLOW_AUTO_FOLLOW_USER`、ブロックが `CANNOT_BLOCK_AUTO_FOLLOW_USER`（いずれも 403）で拒まれる。capsicum は Misskey の知らないコードを文字列にしないので、理由の無い「失敗しました」になる → [#1474](https://github.com/pooza/capsicum/issues/1474)（v2.19）。⚠ **前倒し（上流のタグ同士）の回でも、フォーク独自のコミット（`git log --no-merges <上流タグ>..daisskey`）は別に見る**

### 前倒し: 上流タグ `2026.11.0..2026.11.1`（2026-11-26 記録）

⚠ **fork（`daisskey`）が 2026.11.1 を取り込む前の前倒し**で、上流のタグどうしで差分した（49 commits・重大な脆弱性の修正を含む）。`daisskey` は `d8dfeedd12`（2026.11.0+0）。ダイスキー本番・ステージングとも **2026.11.0+0**、きゅあすきーは **2026.9.1**（いずれも `/api/meta` で実測）。

✅ **actionable なし。**

- ① `autogen/`・② `models/json-schema/`・新規 / 削除 endpoint・endpoint の `required` / `limit` / `requireCredential` / `kind`・④ `router.definition.ts` はいずれも 0 件
- **passive**: `/api/*` の受け口が GET / POST だけになった（misskey-dev/misskey#18190・それ以外のメソッドは未知のパスと同じ扱い）。capsicum の Misskey 実装は POST（と allowGet の GET）しか使っていない
- **passive**: `hashtag` チャンネルの `q` に上限が入った（グループ 32・1 グループ 32 タグ・1〜128 文字・空文字は拒否）。capsicum は `HashtagQuery.orOfAnds` で空のタグを作らない。OR が 33 個以上の条件だけがストリームを張れなくなる（REST の読み込みは残る）
- **passive**: `drive/files/create` に `NO_SUCH_FOLDER` が増えた（消えたフォルダへのアップロード）。`upstream_error_message.dart` に無いので汎用の文言に倒れる
- **passive**: `userList` チャンネルが内部のイベントを流さなくなり、所属の読み直しを 5 秒ごとの poll からイベント駆動へ変えた。クライアントへ転送するのは `note` / `userAdded` / `userRemoved` だけ。リストの削除後は `note` を送らない
- **none**: HTML の解析を `parseUntrustedHtml` へ寄せた（`i/update` のリンク認証・OAuth のクライアント情報）/ 管理者によるアイコン・バナーの解除の配信 / チャットの履歴 / IPv6 のプロキシ / フォロー解除の連合 / 管理コマンド
- **③ `@syuilo/aiscript` は 1.2.1 で据え置き**。2026.11.0 の宿題だった Flash 互換ハーネスは daisskey が 2026.11.0 になっているのでこの回に回した: **6 / 6 pass**（ダイスキー 4・きゅあすきー 2）
- ⚠⚠ **フォークの取り込み（capsicum の外・pooza/misskey）**: `git merge-tree` で、毎回の CI 定義・`package.json` に加えて **`AccountMoveService.ts` と `UserBlockingService.ts` が中身で衝突**する（どちらも依存の注入の並びで、#467 の `AutoFollowService` と上流の `UserListService` を両方残せば解ける）。🔴 **上流はアカウント移行時のリスト引き継ぎを `UserListService.copyMemberships` へ移し、そこにプロキシのフォロー（`createFollowJob`）を持ってきた。**フォークが #344 / #468 で止めていたのは旧い場所なので、**衝突しないまま新しい場所で復活する**（結果ツリーの 240 行目）。取り込むときに同じ形で止める必要がある

### 前倒し: 上流タグ `2026.10.1..2026.11.0`（2026-11-12 記録）

⚠ **fork（`daisskey`）が 2026.11.0 を取り込む前の前倒し**で、上流のタグどうしで差分した（64 commits）。`daisskey` は `481883ac2a`（2026.10.1+0）のまま。ダイスキー本番・ステージングとも **2026.10.1+0**、きゅあすきーは **2026.9.1**（いずれも `/api/meta` で実測）。

✅ **actionable なし。**

- ① は `types.ts` の −1 だけ（`i/2fa/register` の応答から `qr` が消えた）。`entities.ts` / `endpoint.ts`・② の `models/json-schema/`・新規 endpoint・endpoint の `required` / `limit` / `requireCredential` / `kind` はいずれも 0 件。④ の `router.definition.ts` も不変
- **passive**: 他ソフトウェアの引用で、サーバーが取り込み時に本文の `quote-inline`（`RE: <URL>`）を外すようになった（`MfmService.fromHtml` の `hasQuote`）。capsicum は `quote_fallback.dart` で同じものを外しているので二重にはならない。⚠ 取り込み済みの投稿は従来の形のままなので、capsicum 側の除去は残す
- **passive**: Misskey が push の配信先から **404** を受けたときも購読を消すようになった（従来は 410 だけ）。relay の `/push` は 404 を返す経路を持たない（未知 token と利用権なしは 410、混雑・キュー満杯・未設定は 503）
- **passive**: ストリームの `localTimeline` で「他の人への返信を含めない」が、フォロー相手ごとの `withReplies` に関係なく効くようになった / `antenna` が自分の投票状態を載せるようになった（応答の形は不変）
- **none**: `i/2fa/register` の `qr`（capsicum は 2FA の登録を持たない）/ `drive/files` の並び順のインデックス対策 / identicon / ユーザー取得のクエリ削減 / 起動スクリプト
- ⚠ **フォークの取り込み**: fork 独自の変更がある `stream/channels/local-timeline.ts`（fork #448）は上流の修正と自動で混ざる（`git merge-tree` で確認）。衝突はフォークが消した CI 定義・`package.json`・frontend 2 件で、毎回と同じ種類
- ⚠ **サーバーの運用側**: Node v22 のサポート終了・最低版が 24.22.3 / 26.13.1 に上がった・起動スクリプト `scripts/start.mjs` が入り、`NODE_OPTIONS` の `--require` / `--import` の基準ディレクトリが変わる（chubo2 の管轄）
- **③ `@syuilo/aiscript` は 1.2.1 で据え置き**。Flash 互換ハーネスは本番昇格後に回す

**同日の追記（ステージング適用後）**: fork の `merge/2026.11.0`（`4e9bbed566`）がステージング `st2.misskey.delmulin.com` に入り、`/api/meta` は **2026.11.0+0**。fork 独自の変更（autogen・`server/api`・`models/json-schema`・`core` の 15 ファイル）は、`2026.10.1..481883ac2a` と `2026.11.0..merge/2026.11.0` で**変更行が完全に一致**した（上流と同じファイルを触る `MfmService.ts` / `ApNoteService.ts` も含めて崩れていない）。`sw/unregister` は endpoint だけを送ると従来どおり 400 `must have required property 'auth'`。

→ `daisskey` に入ったら（ダイスキー本番は週末の想定）、次の baseline をその SHA にし、Flash 互換ハーネスを回す。

### baseline: `481883ac2a`（**2026.10.1**、2026-11-07 記録）

フォーク（`daisskey`）が 2026.10.1 を取り込んだ。ダイスキー本番は `/api/meta` で **2026.10.1+0**、きゅあすきーは **2026.9.1** のまま。上流の分は下の前倒しで見てあり、actionable の 2 件（#1334 / #1335）は v2.6 で出荷済み。

**フォーク独自の差分（`816846dc6d..481883ac2a` のうち上流 2026.10.1 に無いもの・9 commits）は client 影響なし。**endpoint の `paramDef` と autogen の型は、上流の分を除くと 0 行。

- **passive**: ローカル TL とソーシャル TL（DB・ストリームの両経路）の絞り込みをデフォルトタグの定義に揃え、DB 経路で `withRenotes` を守るようにした（フォーク #448）。応答の形は変わらず、サーバー側で載る投稿が揃うだけ
- **none**: 上流の `normalizeForSearch` の改名への追随 / `drive_file` の index の宣言 / フロントエンドの型 2 件 / docs 3 件

### 前倒し: 上流タグ `2026.10.0..2026.10.1`（2026-10-24 記録）

⚠ **fork（`daisskey`）が 2026.10.1 を取り込む前の前倒し**で、上流のタグどうしで差分した（38 commits）。ダイスキー本番・ステージングは **2026.10.0+0**、きゅあすきーは **2026.9.1**（いずれも `/api/meta` で実測）。

🔴 **actionable 2 件。**どちらも**本番が 2026.10.1 に上がるまでは起きない。**

- [#1334](https://github.com/pooza/capsicum/issues/1334): **ローカル限定の絵文字の条件が狭まった**（misskey-dev/misskey#17406）。リアクション先がリノート / 引用なら、**リノート先の作者もローカル**であることが要る。サーバーは満たさない絵文字を ❤️ に差し替える。⚠⚠ **capsicum の `canReactWith` は上流の `check-reaction-permissions.ts` の移植**なので、上流の判定が動いたら追う。⚠ **これは ①② に 1 行も出ない**（`ReactionService` と frontend の関数の中だけの変更）—— CHANGELOG の Server 節で拾った
- [#1335](https://github.com/pooza/capsicum/issues/1335): **`i/update` がセンシティブな画像をアイコン・バナーに指定するのを拒む**（`AVATAR_IS_SENSITIVE` / `BANNER_IS_SENSITIVE`）。capsicum は表示名などと 1 回の `i/update` で送るので、**保存全体が「保存に失敗しました」で落ちる**。アップロードは `alwaysMarkNsfw` などでサーバー側でセンシティブになりうる。⚠ これも **`types.ts` に出ない**（`errors` は autogen に載らない）

**それ以外は client 影響なし。**

- ① は `types.ts` の +9 だけ（`followApproval*Seconds` と `autoArchiveAt`）。endpoint の `required` / `limit` / `requireCredential` / `kind` の変化は 0 件
- **passive**: ストリーミングのサーバーが `perMessageDeflate: false`・受信 1MiB 上限・**送信バッファが 8MiB を超えた接続を切る**ようになった。capsicum は切れたら再接続する
- **passive**: ハッシュタグの正規化が `normalizeForSearch` から `normalizeTag` に替わった（セキュリティ修正）。中身は同じ NFKC + 小文字化で、**128 文字を超えるタグの扱いが変わっただけ**。`hashtags/*`・`notes/search-by-tag`・ストリームの `hashtag` に 128 文字の上限が付いた。デフォルトハッシュタグは当たらない
- **passive**: 公開の `announcements` が `autoArchiveAt` を過ぎたお知らせを `isActive: true` から外すようになった（サーバー側の絞り込みだけ・packed の形は不変）
- **none**: 未ログインで `requiredRolePolicy` の endpoint を叩いたときの判定 / ルーム招待のブロック / 禁止ワードの URL 正規化 / mfm-js 0.28 の解析の制限（サーバー側の抽出だけ・capsicum の MFM は自前）
- **棚卸しの母数（未使用）**: 新しい利用者設定 `followApprovalLocalSeconds` / `followApprovalRemoteSeconds`（作成から日の浅いアカウントのフォローを申請扱いにする）/ ストリームの `clip` チャンネル（上流はデッキにクリップのカラムを足した）
- ⚠ **サーバーの運用側**: Node の最低版が 22.23.4 / 24.22.1 / 26.12.1 に上がった・Sentry SDK v11 で `sendDefaultPii` が無視される（chubo2 の管轄）
- **③ `@syuilo/aiscript` は 1.2.1 で据え置き**。Flash 互換ハーネスは本番昇格後に回す

→ fork が取り込んだら、`816846dc6d..daisskey` で上流以外の差分（fork 独自のコミット）が無いかだけ確かめ、次の baseline をその SHA にする。

### baseline: `816846dc6d`（**2026.10.0**、2026-10-02 記録）

`179cb2da75`（2026.9.0）..`daisskey`（2026.10.0+0）の差分トリアージ。**92 commits**。⚠ **本番昇格より前の前倒し**で、ステージング `st2.misskey.delmulin.com` が **2026.10.0+0**、**ダイスキー本番は 2026.9.1+1 / きゅあすきーは 2026.9.1 のまま**（いずれも `/api/meta` で実測）。

🔴 **actionable 1 件（[#1201](https://github.com/pooza/capsicum/issues/1201)）: `sw/unregister` の `auth` / `publickey` が必須になった。**

- `required: ['endpoint']` → `required: ['endpoint', 'auth', 'publickey']`。⚠ 上流の意図は権限の強化で、`requireCredential: false` のまま **auth secret (RFC 8291) を知っていること＝購読の所有者**という設計に変えた。あわせて **rate limit 30 回 / 1 時間**が付いた
- ⚠⚠ **ステージングで実測した**（`sw/unregister` は未認証で叩けるので契約だけ確かめられる）。endpoint 単体 → **400 `INVALID_PARAM` / `must have required property 'auth'`**、3 点そろえ → **204**
- capsicum は `MisskeyClient.unsubscribePush` が `createBody({'endpoint': endpoint})` だけを送る。⚠ **プリセット 2 サーバーは影響を受けない** —— モロヘイヤの `/sw/unregister` は本家 API を呼ばず `Misskey::SwSubscription` を**直接 DELETE** している（`misskey_service.rb`）ため。**実害は非プリセットの Misskey と、`PushKeyStore.read` が null になる古いインストール**

**それ以外は client 影響なし。**

- ⚠ **① の `entities.ts` / `endpoint.ts` は 2 回連続で diff が完全に空**（②の `models/json-schema/` と新規 endpoint も空）。動いたのは **`autogen/types.ts` の +21 / −1 だけ**で、⚠⚠ **上の契約変更はこのファイルにしか出なかった** —— **`types.ts` を見ないと `sw/unregister` の必須パラメータ追加を取りこぼす**。**抽出方法の ① に `types.ts` を加えること**
- **none**: `federation/update-remote-user` が `requireCredential: true` + `kind: read:account` + rate limit 30/1h になった（capsicum は federation 系を 1 つも叩いていない）
- **none（⚠ 疑ったが無害だった）**: `sw/register` に **endpoint の検証**が入った（`INVALID_ENDPOINT`）。⚠⚠ **登録が全部弾かれる可能性を疑って実装を読んだ**が、`isValidEndpoint` は **https であること・URL に userinfo が無いこと**だけを見る（**既知プッシュサービスの allowlist ではない**＝SSRF 対策）。capsicum が登録する `https://relay.capsicum.shrieker.net/push/<token>` は両方満たす。⚠ 同じ判定が**配信時にも効く**（`pushNotification` が `continue` する）ので、**http で登録された古い行は黙って配信対象外になる** —— capsicum は https しか登録しないので無関係
- **none**: `ugcVisibilityForVisitor`（`'all' | 'local' | 'none'`）が入り、`notes` / `channels/timeline` / `users/notes` / `users/show` に**未ログイン利用者向けの絞り込み**が乗った。⚠ **capsicum の未認証要求は `/.well-known/nodeinfo` と `/api/meta` だけ**なので当たらない（投稿・ユーザーは常に認証付きで引く）
- **③ `@syuilo/aiscript` は据え置き**。Flash 互換ハーネスは**本番昇格後に回す**（ハーネスはプリセット本番の featured Play を取るため、ステージングでは前倒しできない）

→ 次回は `816846dc6d..daisskey` から差分する。⚠ **本番昇格後にやること 2 つ**: (1) Flash 互換ハーネス、(2) #1201 の修正を実機で確認。

### baseline: `179cb2da75`（**2026.9.0**、2026-09-07 記録）

`e5c8faae29`（2026.7.0+4）..`daisskey`（2026.9.0）の差分トリアージ。⚠⚠ **マイナーが 2 つ上がった**（2026.8.0 と 2026.9.0）。upstream の GA は **2026-09-06**、**ダイスキー本番は同日中に 2026.9.0 へ昇格済み**（`/api/meta` で実測）。

⚠⚠ **① の集約 API 契約（`packages/misskey-js/src/autogen/entities.ts` / `endpoint.ts`）の diff が完全に空。**マイナー 2 つぶんを跨いで **entity フィールドも endpoint も 1 つも動いていない**。②（`models/json-schema/` の diff・新規 endpoint）も空。

⚠ **「空だから変化なし」と読む前にレンジを確かめた。**`e5c8faae29..daisskey` は **77 commits / 179 ファイル / +7,861 −4,975 行**で、レンジ自体は空ではない。`packages/misskey-js/src/autogen/` の 5 ファイルも daisskey に実在する。**検査が空振りしているのではなく、本当に API 契約が動いていない。**

**既存 endpoint の中身は 8 ファイル動いている**（①②では拾えないので個別に見た）。capsicum が叩くのは `notes/reactions` と `notes/translate` の 2 つだけ:

- **passive**: `notes/reactions` から **`allowGet: true` と `cacheSec: 60` が外れ**、可視性チェック（`isVisibleForMe`）が入った。⚠ **capsicum は `dio.post('/api/notes/reactions', ...)` で叩いている**ので `allowGet` の削除は当たらない。可視性チェックも「自分に見えているノートのタイルからしか開かない」ので実質当たらず、当たっても既存のエラー処理に乗る
- **passive**: `notes/translate` が **CW も翻訳対象に含める**ようになった（`cw + "\n-----\n" + text`）。レスポンスの schema は不変。capsicum は結果の文字列をそのまま出すので、CW 付き投稿の翻訳が `翻訳された CW` / `-----` / `翻訳された本文` の 3 行で出る。**表示は成立するので追随不要**（むしろ従来は CW が翻訳されていなかった）
- **none（capsicum 無関係）**: `admin/emoji/import-zip` / `admin/queue/jobs` / `admin/queue/stats`（管理画面）・`i/revoke-token`・`notes/thread-muting/create`・`users/get-frequently-replied-users`（いずれも capsicum から呼んでいない）
- **none（純粋なリファクタ）**: `server/api/stream/channels/main.ts` の +62/−45 は、インラインのコールバックを `@bindThis` 付きメソッドへ切り出しただけ。**送るイベントも条件も変わっていない**。⚠ [#720](https://github.com/pooza/capsicum/issues/720) の streaming 多重化（[#1089](https://github.com/pooza/capsicum/issues/1089)）で読む場所なので、**構造が変わったことだけ記録しておく**

Flash 互換ハーネスは未実施。`@syuilo/aiscript` は **1.2.1 で据え置き**（diff に変化なし）なので、[baseline `9d6b7d05de`](#baseline-9d6b7d05de202672026-08-01-記録) 節の「言語世代が動く圧力がない」判断がそのまま生きる。

→ **actionable なし。**次回は `179cb2da75..daisskey` から差分する。

### baseline: `e5c8faae29`（2026.7.0+4、2026-09-03 記録）

`9d6b7d05de`（2026.7.0+0）..`daisskey`（2026.7.0+4）の差分トリアージ。**upstream の版は 2026.7.0 のまま**で、動いたのは**フォーク側の +1〜+4 だけ**。**endpoint 追加なし・entity フィールド変化なし・packed json-schema 変化なし**（`packages/backend/src/server/api/endpoints/` ・ `packages/backend/src/models/json-schema/` ・ `packages/misskey-js/src/autogen/` の diff がいずれも完全に空）。21 ファイル中の大半は WebUI・docs・CI で、backend は 2 ファイル計 3 行のみ:

- **passive（サーバー側の挙動修正・capsicum に有益）**: `NoteCreateService` のデフォルトタグ付与が**条件反転していた**のを修正（`if (String(data.text).match(tag))` → `if (!...)`。従来は「既にタグがある投稿にだけ足す」＝実質機能していなかった）。ダイスキーの `#delmulin` が投稿本文に無いときに追記されるようになる。**capsicum 側の対応は不要**（送信内容は変えない・重複追記もしない）。⚠ ただしプリセットのデフォルトタグは[インシデント扱いの領域](https://github.com/pooza/capsicum/issues)なので、タグ管理まわりの不具合報告が来たらこの変更日（フォーク +1〜+4 の適用時期）を切り分けの軸に入れる。
- **none（運用のみ）**: `QueueService` の `cleanRemoteNotes` の cron を 4 時 → 2 時へ。
- **none（capsicum 無関係）**: タグセット widget の「エア番組」表示（#419 / #424）・診断系 workflow の削除（#428）・フォーク開発ガイドの docs 追加。いずれも Misskey の WebUI / リポジトリ運用側。

Flash 互換ハーネスは未実施。`@syuilo/aiscript` は据え置き（upstream の版が動いていない）ため、[baseline `9d6b7d05de`](#baseline-9d6b7d05de202672026-08-01-記録) 節の「言語世代が動く圧力がない」判断がそのまま生きる。

→ actionable なし。次回は `e5c8faae29..daisskey` から差分する。

### baseline: `9d6b7d05de`（2026.7.0、2026-08-01 記録）

`589d4ece`（2026.6.0）..`daisskey`（2026.7.0+0）の差分トリアージ。**beta.1 の先読み時点から追加はなく、GA の内容は先読みと同一**だった。

- **`admin/unset-mfa`（新規 endpoint）** — 判定 **none**: 管理者がユーザーの MFA を解除する admin API。capsicum は無関係。beta.1 で先読み済み。
- entity の変化は `AdminUnsetMfaRequest` の型 export 1 行のみ（上記 endpoint に付随）・packed json-schema 変化なし・`@syuilo/aiscript` は 1.2.1 で据え置き。

Flash 互換ハーネス: **6 / 6 pass**（ダイスキー 4 + きゅあすきー 2）。描画コンポーネントは container / mfm / postFormButton で baseline から不変。**ただし実行時点のプリセット本番は 2026.6.0**だった。`@syuilo/aiscript` が据え置きで **Flash の言語世代が動く圧力がない**ため、昇格後の再実施は不要と判断する。**ダイスキー本番は 2026-08-07 の同期で `2026.7.0+0` への昇格を確認済み**（判断どおりハーネスは再実施していない）。

→ actionable なし。**API 契約側は 2026.7.0 の本番適用をそのまま通してよい**。次回は `9d6b7d05de..daisskey` から差分する。

### 前倒し: `2026.7.0-beta.1`（ステージング先読み・2026-07-22 記録）

本番昇格を待たず、ステージング適用中の beta を `589d4ece`（本番 2026.6.0）..`origin/merge/2026.7.0-beta.1` で先読み。**先読みなので基準アンカーは `589d4ece` のまま据え置き**（次回の本番 diff の相手は引き続き daisskey）。

- **`admin/unset-mfa`（新規 endpoint）** — 判定 **none**: 管理者がユーザーの MFA を解除する admin API。capsicum は無関係。
- entity フィールド変化なし・packed json-schema 変化なし・`@syuilo/aiscript` は 1.2.1 据え置き。
- Flash 互換ハーネスは preset 本番サーバー（2026.6.0）依存のため beta 分は未実施。daisskey が 2026.7 に昇格したら回す。

→ **beta.1 時点で actionable なし**。ただし beta.1 は途中段階のため GA までに追加が入りうる。**daisskey が 2026.7 に昇格したら `589d4ece..daisskey` で再確認**（前倒しは昇格判断を早めるための下見であって、確定 triage の代替ではない）。

### baseline: `589d4ece`（2026.6.0、2026-07-22 記録）

`fe064da6`（2026.5.4）..`589d4ece`（2026.6.0）の差分トリアージ。**endpoint 3 本追加のみ・entity フィールド変化なし・packed json-schema 変化なし・`@syuilo/aiscript` は 1.2.1 で据え置き**。

- **`admin/queue/pause` / `admin/queue/resume`（新規 endpoint）** — 判定 **none**: サーバー管理者用のジョブキュー操作。capsicum は無関係。
- **`antennas/remove-note`（新規 endpoint）** — 判定 **⚪ passive**: アンテナのタイムラインから個別ノートを外す additive な操作。capsicum はアンテナ自体の作成・編集・削除は持つ（v2.10・#1052）が、TL から個別ノートを外す導線は無く、未提供でも degrade 不要（probing で自動的に非提供）。将来のエンハンス候補にとどめ起票なし。

Flash 互換ハーネス（`@syuilo/aiscript` 1.2.1 据え置き）: **6 / 6 pass**（ダイスキー 4 + きゅあすきー 2 の featured 全数）。描画コンポーネントは container / mfm / postFormButton で baseline から不変。

v1.50 のユーザー報告（Play スロット描画 #876 / いいね scope #877 / 下書き 400 #879）は、いずれもこの diff とは無関係（`notes/drafts/create`・`flash/like`・`flash/unlike` は baseline から無変更）であることを再確認。

→ actionable なし。**次回は `589d4ece..daisskey` から差分する**。

### Flash 互換 baseline: `@syuilo/aiscript` 1.2.1（2026-07-20 記録）

`tool/flash_compat_check.dart` の初回実行。**6 / 6 pass**（ダイスキー 4 + きゅあすきー 2 の featured 全数）。

- 実際に使われている `Ui:C:*` は **container / mfm / postFormButton の 3 つだけ**。`Mk:api` の呼び出しはゼロ
- ホスト供給変数は `CUSTOM_EMOJIS` / `THIS_ID` / `THIS_URL` 程度
- 検体には**言語バージョンの新旧が混在**している。ダイスキーの「ろぐぼチャレンジ(ダイ大版)」と「同 II」は、配列リテラルが空白区切り（1.0 で禁止された旧構文）かカンマ区切りかだけが違う姉妹版で、**0.16 世代の評価器は両方通す**。前者は作者が deprecated としているが、コーパス中で唯一 pre-1.0 構文を踏む検体でもある（サーバー側で featured から外れると、この網が静かに消える点に注意）

### baseline: `fe064da6`（2026.5.4+0、2026-06-18 記録）

初回トリアージ。`7c9942f0`（2026.5.0-alpha.0）..`fe064da6`（2026.5.4）の範囲を確認:

- **`following/list`（新規 endpoint）** — `read:following`、自分のフォロー一覧を Following entity で返す。判定 **⚪ passive**: capsicum は既存のフォロー一覧取得で代替済み。additive な便利版のため起票なし。

→ actionable なし。**次回は `fe064da6..daisskey` から差分する**。

## 関連

- `docs/mastodon-capsicum-api-watch.md`（Mastodon 版）
- インフラ正本は memory `reference_server_forks`（`~/repos/misskey` = ダイスキー本番のフォーク本体）
