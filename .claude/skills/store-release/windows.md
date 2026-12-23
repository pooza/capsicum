### 4.6 Windows 配布（v1.25〜）

Windows は fastlane を使わず GitHub Actions の windows-latest runner ジョブ ([.github/workflows/windows-release.yml](../../../.github/workflows/windows-release.yml)) でビルドする。**公式配布は Microsoft Store 単独**（[#760](https://github.com/pooza/capsicum/issues/760)、2026-07-02〜）:

- **Microsoft Store 経由** ([#544](https://github.com/pooza/capsicum/issues/544)、2026-05-20 初回審査通過): Partner Center Web UI からの **手動 publish** ルートで Store 公開。**Windows 唯一の公式配布ルート**（[apps.microsoft.com/detail/9np2gr7m2w6p](https://apps.microsoft.com/detail/9np2gr7m2w6p)）
- **自己署名 MSIX（Release 添付）は非公式・非サポート・使わないでほしい**（2026-12-12〜・リリースノートで明示する。下の「添付の MSIX の節」）。経緯（[#423](https://github.com/pooza/capsicum/issues/423) の直配は #760 で表向き廃止、2026-07-05 に案内自体を全面停止、2026-07-19 にエンドユーザー向け `INSTALL.md` を削除）: CI は従来どおり `.msix` + `.cer` を draft Release に添付し**続ける**が、これは **pooza が Store 手動 publish 用に `.msix` を取り出す口**であって、エンドユーザー向けの配布経路ではない。**リリースノート・README・公式サイトのいずれでも import 手順を案内しない**（#599 の Store IAP が Store-install 版でしか動かず、直配版だと投げ銭できない非対称を避けるため）。内部ベータ / 開発検証用の import 手順は [install-internal-beta.ps1](../../../distribution/windows/install-internal-beta.ps1) に閉じる。Windows の配布は Microsoft Store 単独に一本化する

msstore CLI 経由の自動 publish は個人開発者アカウントから Entra ID テナント関連付け UI に到達できず引き続き保留。毎リリースの Store publish は **Partner Center Web UI から手動** が前提。

`pubspec.yaml` の `msix_config.store: false` のまま生成した自己署名 MSIX を Web UI に upload する経路で初回審査通過済み（Store 側で再署名されるため self-signed のまま submit 可）。Store 提出用の `.msix` は draft Release 添付（または CI の `capsicum-msix` artifact）から取り出して使う。

OV コード署名証明書 ([#534](https://github.com/pooza/capsicum/issues/534)) は Store 経由配布が唯一の公式ルートになったため不要（Store 経由は MS が再署名、自己署名直配は #760 で非公式化）。

#### Windows 内部ベータ提出（他 OS の TestFlight / Play 内部トラック相当・[#797](https://github.com/pooza/capsicum/issues/797)）

⚠⚠ **Windows の内部ベータは「やってはいけない」**（2026-08-05 pooza・2026-12-18 に「決まっている方針」「むしろやってはいけない側」と再確認）。**手で入れた MSIX や flight は、その機への本番の配布を遅らせる**（Store が更新の候補に出さない・固着する）。**Windows のネイティブ（C++）を触った版でも、製品版を出してから回収する。**提案もしない。⚠ 以下の A と B は、禁止に至った経緯の記録として残している（2026-12-18 の v2.18 で、この節を読んで「ネイティブを触ったので A を挟むか」と聞いてしまった）。

製品版を Store へ submit する前に、**release ビルドを実機で検証する経路**。iOS の TestFlight / Android の Play 内部トラックに対応する。v1.43 で投げ銭（[#599](https://github.com/pooza/capsicum/issues/599)）を release ビルド検証なしで製品版提出した反省（軽量な検証経路が未確立だった）から手順化した。経路は A の 1 つだけ（B の package flight は使わない）。

⚠⚠ **Store 版ではない MSIX は、よほどでなければ入れない**（2026-12-12 pooza）。手で入れた MSIX（自己署名）は Store 版と同じパッケージ名でも、**Store が自分の配った版と見なさず、更新の候補に出さない**。開発用の Windows がこれで **2.8.1 に取り残され**、誰も気付かないまま「Store 版の確かめに使えない機」になっていた（#1416）。⚠⚠ **入れない**（上の方針）。⚠⚠ **万一入っていたら、確かめ終わったその場で Store 版へ戻す**（下の「戻す手順」）。

**A. CI artifact sideload — ⚠⚠ やってはいけない（記録のみ）。**

CI（`windows-release.yml`）は tag 駆動に加え `packages/capsicum/windows/**` / `pubspec.yaml` 変更の **develop 向け** PR でも走り（⚠ main 向けのリリース PR では走らない・#1146。1.x の release ブランチは `gh workflow run windows-release.yml --repo pooza/capsicum --ref release/x.y.z` で回す）、署名済み `capsicum.msix` + `.cer` を `capsicum-msix` artifact として出す（保持 14 日）。これを取得して信頼ストア import + `Add-AppxPackage` するまでを [install-internal-beta.ps1](../../../distribution/windows/install-internal-beta.ps1) が 1 コマンドに畳んでいる（cert import と install に管理者権限が要るため自動昇格する）:

```powershell
# develop の最新成功ビルドを取得してインストール（run 自動選択）
pwsh distribution/windows/install-internal-beta.ps1
# 特定の run を指定（artifact 保持は 14 日）
pwsh distribution/windows/install-internal-beta.ps1 -Run <run-id>
```

- **カバー範囲**: push 通知 / OAuth / ストリーミング / メディア再生 / UI / SMTC など **投げ銭以外のほぼ全機能**。OS 連携系（[#382](https://github.com/pooza/capsicum/issues/382) / [#559](https://github.com/pooza/capsicum/issues/559) のような native 連携）もこの経路で先行検証できる。
- **カバーしない**: **#599 投げ銭（Microsoft Store IAP）は動作しない**。自己署名 sideload 版はライセンスコンテキストが Store と異なり、`Windows.Services.Store` の購入は成立しない。IAP は製品版を出したあとに確かめる（下の B のとおり、flight は使わない）。
- ARM64 Windows でローカル x64 ビルドが通らない制約（ATL / jni / crashpad）とも独立して回せる（CI 産の x64 MSIX を落とすだけ）。手動の `gh run download` → ダブルクリック運用（従来）を script 化したもの。

**B. MS Store package flight — ⚠⚠ 使わない（2026-08-05 決定）。**

Partner Center の package flight（限定テスターへ Store 経由で配る仕組み）は、**検証手段として使わないし、提案もしない。**「捨てアカウントで受ければよい」も持ち出さない。

- **2026-07-07 に実害が出た。**flight のテスターグループに登録した Microsoft アカウントは、製品版（本番リング）を受け取れなくなる。flight の package が本番より古いと、本番が新しくなっても古い版に固着する。⚠ **submission を削除しても戻らない**（真の blocker はテスターグループのメンバー登録）。wsreset / Store への再サインイン / アンインストールと再インストールのどれでも剥がれない。v1.43 の投げ銭の検証で日常のアカウントを入れた結果、v1.44 の公開後もそのアカウントが 1.43 に固着した。
- 復旧は Partner Center でそのアカウントをテスターグループから外すこと（MS サポートは不要）。

⚠⚠ **したがって、Store から入れた版でしか動かないもの（投げ銭 = [#599](https://github.com/pooza/capsicum/issues/599) / Store の IAP）は、出荷前に確かめる手段が無い。****製品版を出したあとに回収する。**

- **検証待ちを理由に出荷を止めない。**
- **出荷前に観測の手掛かりを仕込んでおく**（Sentry の記録・relay 側の指標）。リリース後にそれを読んで、効いたかどうかを判定する。⚠ 先例: v2.0.1 の [#1248](https://github.com/pooza/capsicum/issues/1248)（「遅れて届いた」「利用不可で返った」「失敗で返った」を別々の記録にして出した）。

**使い分けの原則**:

- ⚠⚠ **既定では何も入れない**（2026-12-12〜）。以前は「毎リリース A を回す」だったが、Store 版を置き換えて更新から外す害のほうが大きい。Windows の確かめは、**Store から入れた製品版で行う**のを基本にする。
- **A を回すのは、Windows のネイティブを触った版だけ。**
- **A で見られないもの（Store の IAP・Store から入れた版に固有の挙動）は、製品版で確かめる。**flight へは進まない。
- `Add-AppxPackage` は同一 identity（`9AFBB08E.capsicum`）を置き換える。**どの端末でも、確かめ終わったら Store 版へ戻す**（下の「戻す手順」）。

**戻す手順（⚠⚠ A を回したら必ず・省かない）**:

1. 念のため `%APPDATA%\net.shrieker\capsicum\` を別の場所へ写す（アカウント・設定・DB はここにあり、外しても消えない作りだが、版が大きく動くときの保険）
2. `Get-AppxPackage 9AFBB08E.capsicum | Remove-AppxPackage`
3. Microsoft Store で capsicum を入れ直す
4. `Get-AppxPackage 9AFBB08E.capsicum | Select-Object Version, SignatureKind` が **`Store`** になったのを確かめる。⚠ `Developer` のままなら戻っていない
5. 起動して、アカウントと設定が残っているのを見る（プッシュの鍵は起動時に作り直される）

⚠ **戻したかは、Store へ公開した直後のチェック（下の「毎回手順」の 8）でもう一度見る。**

#### MSIX

タグ駆動 (`v*.*.*`) で `windows-release.yml` の `msix` ジョブが起動し:

1. windows-latest (x64) で `flutter build windows --release`（jni transitive のため Microsoft OpenJDK 21 を `actions/setup-java` で導入）
2. Repository Secrets `WINDOWS_SELFSIGNED_PFX_BASE64` / `WINDOWS_SELFSIGNED_PFX_PASSWORD` から PFX を復元（未投入時は ephemeral cert にフォールバック、warning 出力）
3. `dart run msix:create --certificate-path ... --certificate-password ...` で **署名済み** `capsicum.msix` を生成（msix package が内部で signtool を呼ぶ）
4. PFX から公開鍵 `.cer` を抽出
5. `capsicum.msix` + `capsicum-signing.cer` を **draft Release** に添付（pooza が GitHub UI で publish 判断）

Microsoft Store への publish は msstore CLI 自動化が保留中のため、§「Microsoft Store 手動 publish の毎回手順」に従って Partner Center Web UI から手動で行う（同じ `capsicum.msix` を upload）。

draft で生成するのは「リリース作業の委託範囲」(自動公開はしない) ルールに従う。

#### 自己署名証明書の投入手順（一度だけ、[#423](https://github.com/pooza/capsicum/issues/423)）

PFX を Mac 側で生成して Repository Secrets に投入する。Subject は `pubspec.yaml` の `msix_config.publisher` (`CN=0B8EE9C3-CB07-4EBE-B8B8-B73E973AEE42`) と完全一致させる必要がある。

1. **PFX 生成** (Mac で openssl):

   ```sh
   # 任意のパスワードを決める
   PASSWORD="$(openssl rand -base64 24)"
   echo "$PASSWORD"  # 控える (secrets.env と同等の機密扱い)

   # 秘密鍵 + 自己署名証明書を生成 (5 年有効、Code Signing EKU)
   openssl req -x509 -newkey rsa:4096 -keyout capsicum-signing.key -out capsicum-signing.crt \
     -days 1825 -nodes \
     -subj "/CN=0B8EE9C3-CB07-4EBE-B8B8-B73E973AEE42" \
     -addext "extendedKeyUsage=codeSigning"

   # PFX (PKCS#12) にまとめる
   openssl pkcs12 -export -out capsicum-signing.pfx \
     -inkey capsicum-signing.key -in capsicum-signing.crt \
     -password pass:"$PASSWORD"

   # base64 化 (macOS では直接クリップボードへ)
   base64 -i capsicum-signing.pfx | pbcopy
   ```

2. **GitHub Repository Secrets に投入** (`https://github.com/pooza/capsicum/settings/secrets/actions`):
   - `WINDOWS_SELFSIGNED_PFX_BASE64`: 上記 base64 文字列
   - `WINDOWS_SELFSIGNED_PFX_PASSWORD`: 上記 `PASSWORD`

3. **生成物の保管**: `capsicum-signing.pfx` 本体と `PASSWORD` は **secrets.env と同等の機密扱い** で保管。再生成するとエンドユーザーが信頼ストアに再 import 必要になる。

投入後の最初のタグ駆動ビルドで `msix` ジョブが署名済み MSIX を生成する。

#### 自己署名 PFX の rotation / 失効対応 runbook

PFX は 5 年有効。**期限切れ・流出疑い・鍵管理ホスト退役のいずれかが発生したらローテーションする**。流出した場合、当該 cert で署名された任意 MSIX が既存ユーザーの `TrustedPeople (LocalMachine)` に対して auto-trust されるため、迅速な対応が必要。

ローテーション手順:

1. 上記「自己署名証明書の投入手順」を再実行し、新しい PFX を生成 → Repository Secrets を上書き
2. 次の通常リリース (または hotfix) で新 cert 署名 MSIX を draft Release に出す
3. 内部ベータ / 開発検証環境では、証明書ローテーション後の初回起動前に新 `.cer` を `TrustedPeople` に再 import する（[install-internal-beta.ps1](../../../distribution/windows/install-internal-beta.ps1) が import まで畳んでいる）。旧 `.cer` は `Cert:\LocalMachine\TrustedPeople` から該当エントリを削除する。**エンドユーザー向けのリリースノートには自己署名証明書の再 import 手順を書かない**（公式配布は Microsoft Store 単独で証明書 import は発生しない）

流出が確定した場合の追加対応:

- 旧 cert の Subject Key Identifier / Serial Number を release notes と [capsicum-site](https://capsicum.shrieker.net) にアナウンスし、エンドユーザーに `Cert:\LocalMachine\Disallowed` への追加 (`Set-Location Cert:\LocalMachine\TrustedPeople; Get-ChildItem | Where-Object {<対象cert>} | Move-Item -Destination Cert:\LocalMachine\Disallowed`) を案内
- OV cert 取得 (#534) を前倒しできるか検討。OV 経路に切り替われば自己署名 cert は不要になり、再発防止できる

`pubspec.yaml` の `msix_config.publisher` (`CN=0B8EE9C3-…`) を変更すると、Microsoft Store の identity 紐付け (#544) で再申請が必要になるため、ローテーション時の Subject 変更は避ける。

#### Microsoft Store 手動 publish の毎回手順（毎回・[#544](https://github.com/pooza/capsicum/issues/544)）

タグ駆動ビルドで draft Release に添付された `capsicum.msix` を Partner Center Web UI から手動で submission する。初回審査は 2026-05-20 通過、以降は同じ流れで毎リリース回す。

> ⚠⚠ 提出の前に内部ベータを挟んではいけない（本番の配布が遅れる。Windows のネイティブを触った版も同じ・§「Windows 内部ベータ提出」の冒頭）。確かめは Store から入れた製品版で行う。#599 IAP も製品版で確かめる。

1. **Partner Center にログイン**: <https://partner.microsoft.com/dashboard> → アプリ「capsicum」(`identity_name=9AFBB08E.capsicum` / `publisher_display_name=小石達也`)
2. **新規 Submission を開始**
3. **Packages**: draft Release に添付された `capsicum.msix` をそのまま upload（`msix_config.store: false` のままで OK、Store 側で再署名される）
   - ⚠ **upload 後の検証が終わるまで Save を押さない。**2026-11-23（v2.14.0）に検証の途中で押したところ、申請の Packages が緑にならず、パッケージ画面を開き直しても Save が押せなくなった。選び直しや削除を重ねても戻らず、**しばらく画面遷移を繰り返すうちに押せるようになった**（検証の完了待ちだったとみられる）。⚠ 押してしまったら選び直さずに待ち、戻ったら**同じ版の行が 1 つだけ**かを確かめる
4. **Submission Options > Notes for Certification**: 毎回必須。確定文面・根本原因・Windows 固有の注意は [msstore-review-notes-login.md](../../../docs/msstore-review-notes-login.md) を single source of truth とする（capsicum は OAuth + 外部サーバー前提のため、書かないと Policy 10.3.1 *App Is Testable - Test Account* で差し戻し）
5. **System Requirements (推奨環境)**: 「イマーシブヘッドセット」項目に **明示的にチェックを入れる**罠あり（実体としては不要だが、UI が空欄を許容せず submission に進めない仕様。2026-05-16 にはまった経緯あり、参考: <https://mstdn.b-shock.org/@pooza/116586587890264199>）
6. **Submit for certification**: Microsoft 公称の認定期間は最大 1-3 日（初回は 3-7 日）だが、**実績では問題がなければ 1 時間程度で通過することが多い**（Android と同様に速い）。数時間経っても Pending のままなら審査で引っかかっている可能性を疑う。通過後に Store listing が自動で publish される
7. **動作確認**: Store からインストールして SmartScreen 警告なしで起動できることを確認
8. ⚠⚠ **手で入れた MSIX が残っていないかを見る**（2026-12-12〜・#1416）。手元の Windows のそれぞれで `Get-AppxPackage 9AFBB08E.capsicum | Select-Object Version, SignatureKind` を打ち、`SignatureKind` が **`Store`** であること。`Developer` が残っていたら、§「Windows 内部ベータ提出」の「戻す手順」で戻す。⚠ 残っている機は Store の更新から外れ、次の版の確かめに使えなくなる

msstore CLI 経由の自動 publish は個人開発者アカウントから Entra ID テナント関連付け UI に到達できず引き続き保留のため、毎リリース手動で行う。

#### Microsoft Store credential 投入手順（将来 msstore CLI 自動 publish が再開した時のみ）

現状は §「Microsoft Store 手動 publish の毎回手順」を毎リリース回しているため credential 投入は不要。将来 msstore CLI 自動 publish の再挑戦が成立した時点で、Repository Secrets `MS_STORE_CLIENT_ID` / `MS_STORE_CLIENT_SECRET` / `MS_STORE_TENANT_ID` を投入すると `windows-release.yml` の publish step が自動有効化される構造を残してある（現在 secrets 未投入時 skip 動作）。

#### GitHub Release のリリースノート（添付の MSIX の節）

GitHub の Release には CI が `capsicum.msix` と `.cer` を添付する（pooza が Store へ提出するときに取り出す口）。公開した Release では誰でも落とせる。

⚠⚠ **2026-12-12 に立場を変えた（pooza）**: 以前は「リリースノート・README・公式サイトのどこにも書かない（黙認）」だった。今後は**明確に使わないでほしい**立場で、リリースノートにそう書く（v2.18〜）。pooza の気持ちとしては禁止したい —— 投げ銭をしないまでも、**投げ銭の入口すら無いもの**を使ってほしくない。加えて、入れると Store 版と置き換わり、**Store の更新の候補に出なくなる**（開発用の Windows が 2.8.1 に取り残された・#1416）。

- **Linux の節の直後に、次の節を毎回そのまま入れる**（文面は固定）
- ⚠ **入れ方（`.cer` の import・`Add-AppxPackage`）は書かない。**README と公式サイトにも書かない（書くと、かえって存在を知らせる）
- Windows の節（Store のリンクだけを並べる節）は作らない（[github-release.md](github-release.md) の「プラットフォーム列挙の節は作らない」）

````markdown
## 添付の `capsicum.msix` について

この Release に添付している `capsicum.msix` は、Microsoft Store への提出に使うものです。**使わないでください。**入れると Microsoft Store 版と置き換わり、Store の更新を受けられなくなって、新しい版が出ても古いまま取り残されます。投げ銭の入口もありません。Windows では [Microsoft Store 版](https://apps.microsoft.com/detail/9np2gr7m2w6p)をお使いください。どうしても使う場合は、これらを承知のうえで自己責任でお願いします。
````

#### Windows ローカルビルド確認

```sh
cd packages/capsicum
flutter build windows --release
dart run msix:create  # 未署名で生成 (開発者モード ON の Windows でのみ動作)
# build/windows/x64/runner/Release/capsicum.msix
```

ローカル MSIX は未署名のため、Windows 側で「開発者モード ON」 (Settings → For developers → Developer Mode) の状態でのみ `Add-AppxPackage` できる。CI 経由の署名済み MSIX は信頼ストア import 後であれば開発者モード不要。

