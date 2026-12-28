# Windows 11 setup

Windows 11 の actual daily environment を、GUI / creative / communication / input / development toolingまで含めて再現する。

machine bootstrapのcanonical entrypointはroot `bootstrap.ps1`。WinGetを直接列挙して実行する運用は廃止し、miseがdesired stateを適用する。

## Fresh setup

PowerShell:

```powershell
irm https://raw.githubusercontent.com/rebuildup/pc-setup/main/bootstrap.ps1 | iex
```

既存checkoutから:

```powershell
.\bootstrap.ps1
```

platform wrapperも同じroot flowへ委譲する:

```powershell
.\platforms\windows-11\bootstrap.ps1
```

## Bootstrap model

```text
WinGet
  -> Git + mise
  -> mise bootstrap
     -> Windows foundation SDKs through WinGet
     -> portable developer tools through mise
     -> ~/.dotfiles checkout
     -> Windows post-bootstrap boundary
  -> best-effort desktop apps from apps.psd1
  -> Notion official MSIX
  -> Microsoft Store-specific apps
```

### Mandatory Windows foundation via mise

root `mise.toml` の mandatory Windows package phase には、bootstrap / development foundation を残す。

- Git
- PowerShell 7
- .NET SDK 10
- Android Studio
- Tailscale

これらは fail-fast。Git と mise 自体も bootstrap dependency。

AWS CLI と Google Cloud SDK は machine-wide mandatory ではありません。利用するホストで任意に導入し、認証先はコマンドごとに明示します（ADR-0029）。既存の認証設定やインストール済みバイナリを bootstrap は削除しません。

### Best-effort desktop apps

GUI / desktop application は `platforms/windows-11/desktop/apps.psd1` が canonical inventory。

- Vivaldi
- Discord
- PowerToys
- WizTree
- Google 日本語入力
- Logitech G HUB
- Slack
- Microsoft Teams
- Visual Studio Code
- Adobe Creative Cloud
- kanata GUI

root bootstrap は `install-apps.ps1` を呼び、各 app を exact package ID で個別に導入する。1件の installer failure は warning として残し、残り app と bootstrap 全体は続行する。

一方、`verify.ps1` は同じ `apps.psd1` を読み、missing app を failure として扱う。つまり bootstrap continuity と desired-state completeness を分離する。

### Notion official MSIX boundary

NotionはWinGetのNSIS installerをmandatory mise phaseでは使用しない。vendor installer failureが他のmachine setup全体を停止させた実機事例があるため、root PowerShell adapterがNotion公式のMSIX endpointを使用する。

- x64: `https://www.notion.com/desktop/windows-msix/download`
- arm64: `https://www.notion.com/desktop/windows-msix-arm/download`

既存のlegacy WinGet/NSIS版またはMSIX版があれば再インストールしない。自動MSIX installが失敗した場合はwarningとして後続bootstrapを継続するが、`verify.ps1`ではNotion不在をfailureとして扱う。

### Portable tools via mise

OSごとにWinGet packageを重複宣言せず、`mise.global.toml [tools]` を共有する。管理対象・版・OS 条件の正本は [`mise.global.toml`](../../.mise.global.toml) であり、管理範囲と配布方針は [ADR-0031](../../docs/adr/ADR-0031.md)、所有境界は [ADR-0029](../../docs/adr/ADR-0029.md) が定める。Rust は project-scoped (後述)。

### Rust on Windows

Rust は machine-global から外れ、プロジェクトスコープ (ADR-0031)。Rust を使う project の `mise.toml` / `rust-toolchain.toml` が toolchain を宣言し、mise の `core:rust` backend が rustup を前提に入れる。machine-global の `rust = "stable"` と cargo backend tool (`cargo-clean-all` 等) は 2026-12 に全廃した。

- 旧 policy (`scripts/toolchain/applyGlobalMise.ps1` が Windows 用 copy に `disable_tools = ["rust"]` を注入) は 2026-11-04 に破棄した。当該 machine には rustup.rs の standalone rustup が存在せず、guard は mise 自身の rustup + stable toolchain を PATH から隠すだけで、`cargo` / `rustc` が一切使えない状態を招いていた。
- 2026-10-17 の incident (mise shim を 1 回呼んだだけで既存 rustup toolchain の `rustc.exe` / `cargo.exe` が消えた) は standalone rustup と mise Rust の**併用**で起きた。併用は禁止のまま: standalone rustup (`~/.cargo/bin`) をこの machine に入れない。Rust の正本は project の mise 宣言だけであり、project で使う場合はその directory で `mise install` する。
- `scripts/toolchain/windowsMiseConfig.ps1` が注入する `RUSTUP_HOME` / `CARGO_HOME` (`%LOCALAPPDATA%\mise\...`) と `auto_install_disable_tools = ["rust"]` は project-scoped Rust 用に残す。shim が toolchain を勝手に入れないよう、install は project 内で明示的に行う。

### Optional apps and pending items

`apps.psd1` の `Optional = $true` は任意アプリ (Microsoft Teams)。

- 導入に失敗したら `%LOCALAPPDATA%\pc-setup\pending-apps.json` に記録し、以後 `install-apps.ps1` は自動再試行しない。再試行したい場合はその entry を削除する。
- `verify.ps1` は未導入でも FAIL にせず WARN (pending) とする。必須の開発環境の成立を妨げない。
- Tailscale の backend が `Running` 以外 (`NoState` / `NeedsLogin` など) の場合、verify は WARN (手動境界) とする。認証・node 登録・Serve 設定は自動実行せず、既存の node identity を変更しない。

### PowerShell

Windows の PowerShell は WinGet 管理の `Microsoft.PowerShell` を正本とし、`mise.global.toml` の `powershell` は Linux/macOS 限定。

Machine PATH で x86 版 (`Program Files (x86)\PowerShell\7`) が x64 版より先にある場合、`pwsh` は x86 版に解決される。Machine PATH は User PATH より先に評価されるため、User 側では直せない。

```powershell
pwsh -NoProfile -File platforms/windows-11/paths/powershellPath.ps1          # plan のみ
pwsh -NoProfile -File platforms/windows-11/paths/powershellPath.ps1 -Apply   # 管理者 shell で実行
```

並び順だけを変更し、PATH entry も PowerShell 本体も削除しない。変更前の PATH は `%LOCALAPPDATA%\pc-setup` に保存する。

`winget:Microsoft.PowerShell` は MSI と MSIX のどちらの package も同じ正本として導入されうる。MSIX の場合 `pwsh` は `%LOCALAPPDATA%\Microsoft\WindowsApps\Microsoft.PowerShell_<ver>_x64__<publisher>\pwsh.exe` の per-user 実行エイリアスに解決される。`verify.ps1` は MSI path・MSIX `InstallLocation`・実行エイリアスのいずれにも一致すれば正本として受理する。

### Herdr

実機の Herdr は GitHub backend (`github:herdrdev/herdr`、aqua registry より新しい)。Windows だけこの宣言を `mise.global.toml` に置き、Linux/macOS は従来の registry entry のまま。`mise.global.lock` には Windows の GitHub backend entry を追加している。

#### server lifecycle (#513)

herdr server の常駐は `herdr/install-server.ps1` が管理する Scheduled Task `HerdrServer` が担い、payload は `herdr/ensure-server.ps1`。Task Scheduler の job object (kill-on-close) 内から直接起動した server は `detached_server_daemon=false` になり `herdr machine add` の readiness gate を通らないため、ensure は upstream と同じ `Win32_Process.Create` + `DETACHED_PROCESS` 経路で実バイナリ (`mise which herdr`、shim 不可) を session 0 へ spawn する。稼働中 server は止めない。detached=false の旧 server からの cutover は operator が `herdr server stop` で旧 server を止め (pane は終了する)、ensure を再実行して detached server を立て直す手順。stable v0.9.5 に server 単体の handoff 機構はない (`herdr update --handoff` は binary update 専用)。watchdog の herdr lane (`monitor/watchdog.ps1`) も同じ WMI spawn を使う。契約は `tests/testHerdrServerContract.ps1` が静的検証する。

#### SSH listener (#514)

herdr の remote access endpoint は user-level の sshd listener (`ssh/`) が担う。service sshd (port 22) は elevated admin lane であり、SSH session が High integrity になるため herdr の `allow_unelevated_clients` を満たさない。listener は tailnet IPv4:22222 のみを bind し、全鍵を `HerdrBridgeWrapper.exe` の forced command 経由に限定する (console 非表示 + `SSH_ORIGINAL_COMMAND` 実行)。

- `ssh/install-listener.ps1` が payload (`ssh/payload/`) を `%USERPROFILE%\.ssh\win-sshd\` と `%USERPROFILE%\.local\bin\` へ展開し、host key 生成 (既存は保持)・C# payload の compile・Scheduled Task `HerdrSshListener` / `HerdrConsoleJanitor` 登録まで行う。`-Uninstall` は task のみ除去する。
- **port 22222 の所有者はこの listener のみ**。`tailscale serve` が同 port を claim すると tailscaled が先に bind して listener が起動できず、serve 経由の session は elevated service sshd に落ちる。serve への 22222 mapping 追加は禁止 (watchdog の `ssh-listener` lane が `tailscaled` owner を conflict として報告する)。
- watchdog は `ssh-listener` subsystem で tailnet IP 解決 → port owner 検証 → banner probe の stage を分けて監視し、listener 不在時は task 起動、banner wedge 時は threshold + established session ゼロを条件に task 再起動で復旧する。契約は `tests/testSshListenerContract.ps1` が静的検証する。

### Rex

Rex (https://www.superlogical.com/rex) は agent execution runtime の Windows 側 desired state。WinGet package は存在しないため、`platforms/windows-11/install-rex.ps1` が preview channel の公式 artifact index (`blob.superlogical.com/api/releases/rex/preview`) から windows 向け zip を取得し、SHA-256 を照合して `%LOCALAPPDATA%\Programs\Rex` へ展開する。管理者権限は不要。

- user PATH への追加と `rex server install --user`(HKCU Run によるサインイン時起動)まで自動化する。
- 常駐 Windows Service 化 (`rex server install`、管理者権限とアカウントパスワード入力が必要) は手動境界とし、自動実行しない。
- beta 期間中は Windows server が tester enrollment を要求するため、install または server 登録が失敗しても bootstrap は継続する。`verify.ps1` は未導入を FAIL ではなく WARN (pending) として報告する。

channel / pin 判断は [`ADR-0026`](../../docs/adr/ADR-0026.md) を参照。

## Microsoft Store boundary

miseのWinGet managerではStore sourceをこのrepositoryの要件どおり明示できないため、Store product IDをroot PowerShell adapterが扱う。

- ChatGPT: `9PLM9XGG6VKS`
- Microsoft PC Manager: `9PM860492SZD`

region/account availabilityに依存する場合はWARNにし、regionを自動変更しない。

## Tailscale / WSL SSH

Windows host の Tailscale client 自体は通常の `bootstrap.ps1` で導入する。tailnet enrollment は secret-backed post-bootstrap boundary とし、interactive browser loginを bootstrap から開始しない。

secret-free contract は `platforms/windows-11/tailscale.psd1` に保持する。

- Infisical site: `https://secrets.rebuildup.dev`
- environment: `prod`
- path: `/infrastructure/tailscale`
- required secret: `TAILSCALE_OAUTH_CLIENT_SECRET`
- Tailscale device tag: `tag:personal-device`
- tailnet TCP `2222` -> `tcp://127.0.0.1:2222` (Ubuntu SSH)
- tailnet TCP `2223` -> `tcp://127.0.0.1:2223` (Ubuntu2 SSH)

Tailscale 側の OAuth client は `auth_keys` scope と `tag:personal-device` の発行権限を持たせ、その client secret を上記 Infisical path に保存する。secret value は repository や PowerShell profileへ保存しない。

Infisical CLI の認証が利用可能になった後、Windows PowerShell 7 から実行する。

```powershell
$env:INFISICAL_API_URL = 'https://secrets.rebuildup.dev/api'
infisical login --domain=https://secrets.rebuildup.dev
.\platforms\windows-11\setup-tailscale.ps1
```

setup script は Infisical から OAuth secret を runtime injectionし、未接続の host だけを persistent / preauthorized node として登録する。既に Tailscale backend が `Running` の host は既存 node identity を維持し、再登録しない。

`tailscale status --json` の出力は UTF-8 で decode する。Windows PowerShell 5.1 が console の OEM code page で decode すると、日本語 Windows では Health 文字列が文字化けして `ConvertFrom-Json` が失敗するため、status / serve の呼び出しは一時的に UTF-8 へ切り替えて実行する。

status が取得・parse できない場合は **fail closed** とし、node 登録 (`tailscale up --auth-key`) へ進まない。状態不明を「未接続」と誤認して既存 node を再登録する経路はない。`BackendState` が判明して `Running` 以外 (`NeedsLogin` / `Stopped` など) の場合だけ登録処理へ進む。

その後 Tailscale Serve を idempotent に収束させるため、WSL 側の SSH endpoint は従来どおり Windows localhost にだけ bind したままでよい。LAN interfaceへ `2222` / `2223` を直接公開しない。

詳細な authority / recovery boundary は [ADR-0011](../../docs/adr/ADR-0011.md) を参照。

### WSL の default distro

引数なしの `wsl` は Windows 側の default distro を起動する。`converge.ps1` の `wsl-default` step がこれを `Ubuntu` に収束させる（`wsl.exe -l -v` の `*` マーカーを確認し、異なれば `wsl.exe --set-default` を実行）。distro 名は `-WslDefaultDistro` 引数または `PC_SETUP_WSL_DEFAULT_DISTRO` で変更できる。対象 distro が未登録なら skip、`wsl.exe` 非搭載でも skip する。

default *user* は distro 内側の `/etc/wsl.conf` が持ち、`platforms/ubuntu-wsl/configureDistribution.sh` が bootstrap 時に `[user] default=<起動ユーザー>` を冪等に書き込む。変更は次回 distro 起動（`wsl --terminate` / `wsl --shutdown`）から有効。

## Unattended runtime recovery (watchdog)

network / Tailscale / SSH (sshd) / herdr の runtime 死活を無人で検出・段階復旧する watchdog を `watchdog.ps1` + `watchdog.psd1` + `install-watchdog.ps1` で管理する。契約の正本は [ADR-0036](../../docs/adr/ADR-0036.md)。

```powershell
# 管理者 shell で 1 回だけ実行 (SYSTEM task 登録 + ProgramData 配備に昇格が必要)
pwsh -NoProfile -ExecutionPolicy Bypass -File platforms/windows-11/monitor/installWatchdog.ps1

# 検出のみ (復旧 action なし)
pwsh -NoProfile -File platforms/windows-11/monitor/watchdog.ps1 -Scope All -Check

# 契約テスト (非破壊。task 未配備の環境では live-state 検査を skip)
pwsh -NoProfile -File platforms/windows-11/tests/testWatchdogContract.ps1
```

- 2 つの Scheduled Task を登録する: `pc-setup-watchdog` (SYSTEM / ServiceAccount / Highest: network/Tailscale/sshd。**ログイン非依存**で AtStartup + 繰り返し) と `pc-setup-watchdog-user` (Limited / Interactive: ssh-listener + herdr server ensure。user session 必須のためログイン依存)。herdr server / SSH listener が unelevated でなければ通常 client が制御できないため、権限 lane を分ける。
- `ssh-listener` subsystem は tailnet IP:22222 の owner が `sshd.exe` (win-sshd listener) であることを stage 分け (tailnet IP 解決 → port owner → banner) で監視する。`tailscaled` が owner の場合は serve conflict として報告のみ行い、自動復旧しない (serve mapping は operator 判断)。
- 実行体は `%ProgramData%\pc-setup\watchdog\` へ配備され (ACL: Administrators/SYSTEM=Full、Users=Read&Execute)、両 task はその copy を指す。作業 checkout の branch 切替・削除に依存しない。watchdog.ps1/psd1 の変更は installer 再実行で deploy copy を refresh する。
- state は lane 別: System lane は `%ProgramData%\pc-setup\state\watchdog\`、Herdr lane は `%LOCALAPPDATA%\pc-setup\state\watchdog\` (`status.json` / `subsystems.json` / 日次 log)。
- 復旧は 1 tick 1 action の段階式で、cooldown・日次上限・メモリガードを持つ。ガードは hard floor (available < `DeferRemediationBelowMB` または free commit < `DeferCommitFreeBelowMB` で検出のみ + CLI probe の light-mode 化) と expensive-action floor (`DeferExpensiveActionBelowMB` 未満では herdr spawn / tailscale up / adapter restart のみ延期) の 2 段。hard floor 発動時は `Memory.Relief` が bounded な `EmptyWorkingSet` trim (レビュー済み `AllowedProcesses` のみ、最大 `MaxTrimPerRun` 件、kill なし・接続維持、除外 list 優先 + cooldown/日次 cap) で物理 RAM を実際に回収する — P/Invoke shim は `WatchdogMemTrim.dll` に cache され健全 tick が compile を warm し、枯渇時に csc を spawn しない。bookkeeping は `memory-relief.json` に分離。status.json の `memory` object が top consumer を記録し、日次 log は `LogRetentionDays` で回収する。network は disabled adapter の wedge を `Enable-NetAdapter` で先に処理してから `FlushDns` → `RenewDhcp` → `RestartAdapter` の stage ladder に入る。Tailscale node 再登録・`~/.ssh` 変更・健全 service の restart は行わない (保全契約は ADR-0036 §4)。
- action 後は `PostActionVerifySeconds` 後に 1 回だけ `-IsCheck` 再検証し、`failed`/`wedge` なら `RetryDelaySeconds` 後に cooldown bypass の bounded retry を 1 回だけ実行する (`RetryFailedVerify`)。sshd wedge は banner probe で検出し、`RestartOnWedge=$true` でも established SSH session が 1 本でもあれば restart を延期する (session 切断を伴わない)。System lane task は昇格配備時に NetworkProfile 10000/10001 と SCM 7034 の event trigger を持つ (polling を置き換えず補完)。
- 復旧時間目標 (単一 fault で外部接続 ≤ 4〜5 分、検出間隔 180s が正本) は ADR-0036 §8。event 駆動の復旧 (SCM failure action / post-action verify + retry / event trigger / SCM 原因記録) は §7。

## dotfiles

`~/.dotfiles` のcheckout自体はmiseが用意する。

`platforms/windows-11/converge.ps1` は `~/.dotfiles` をfast-forwardした後、`script/link.ps1 -Apply` でuser-level configをlinkする。adapterはadoption-firstで、既存のfile/directoryや異なるsymlinkを置き換えず、未作成のentryだけをlinkする。`link.ps1` の失敗 (missing script / real anomaly) はconvergeの `dotfiles-link` errorとして記録する。WSL側をcanonicalとはしない。

例外として、統一 `agent` ランチャー（rebuildup/dotfiles PR #46）はBun + TypeScriptの単一実装（`script/agent.ts`）でWindows nativeを直接サポートする。symlink不要で、以下で起動できる:

```powershell
& ~\.dotfiles\script\agent.ps1 check
& ~\.dotfiles\script\agent.ps1 opencode zen -- run "explain this repo"
& ~\.dotfiles\script\agent.ps1 opencode-zen -- run "..."   # shortcut form（TOML由来）
& ~\.dotfiles\script\agent.ps1 shortcuts create            # ~/.local/bin に最小 .cmd を生成
```

Secret注入は `script/with-secrets.ps1`（`infisical.exe` をWindows nativeで起動）。`config/agents.toml` は全OS共通のsource of truth。引数の忠実な渡し方にはPowerShell 7.3+を推奨（entry scriptが `$PSNativeCommandArgumentPassing = 'Standard'` を設定）。`bun` と `pwsh` はmise bootstrap（`mise.global.toml` / mandatory package）で揃う。

### agent 実行経路の process mitigation

coding agent (devin CLI 等) の実行経路では `ENFORCE_REDIRECTION_TRUST` process mitigation が有効で、agent 配下プロセスは boot 以降に作成された reparse point (symlink / junction) を native API で traverse できない。dotfiles の配備・検証は Scheduled Task 等の agent tree 外経路で行い、agent がネイティブに読む設定 (git config 等) は symlink ではなく実 file 経路 (`GIT_CONFIG_GLOBAL`) で提供する。観測 matrix・probe・互換契約は [`agent-compat/guide.md`](agent-compat/guide.md) と ADR-0037 を参照。

## Manual/vendor boundaries

次はpackage presenceだけでは完了しない。

### Adobe

Creative Cloudへログイン後:

- After Effects
- Illustrator

をインストールする。

### Cubase / Steinberg

Steinberg Download Assistantを使い、ライセンスに従ってCubaseを導入する。

### Visual Studio

pc-setup は特定の製品 ID (例: `Microsoft.VisualStudio.2022.Community`) を要求しない。どの edition / 年版 (2022 Community、2026 Insiders、Build Tools など) でもよく、`verify.ps1` が `vswhere` で次の **capability** を検証する。

- MSVC x64/x86 build tools (`Microsoft.VisualStudio.Component.VC.Tools.x86.x64`)
- Windows 10/11 SDK (`Microsoft.VisualStudio.Component.Windows1[01]SDK.*`)

不足していても Visual Studio の構成は自動変更しない (installer 実行・workload 追加/削除なし)。FAIL として報告するだけで、Visual Studio Installer での追加は手動。C++ / .NET desktop の workload は未導入なら WARN のみ。

active projectに必要なworkloadだけをVisual Studio Installerから有効化する。

主な候補:

- Desktop development with C++
- .NET desktop development
- Windows App SDK / WinUI related components

### Keyboard

- OS/kernel 層のベース配列 (Onishi 25-key): `platforms/windows-11/keyboard/onishiMap.psd1` (`platforms/macos/keyboard/onishi.json` と同一配列) を `HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layout\Scancode Map` (`REG_BINARY`) に直接書き込む。ChgKey は不要。
- kanata: runtime/layer based remap (presence だけで設定完了とは判定しない)

```powershell
pwsh -NoProfile -File platforms/windows-11/keyboard/applyScancodeMap.ps1                  # plan のみ
pwsh -NoProfile -File platforms/windows-11/keyboard/applyScancodeMap.ps1 -Apply           # 書き込み (管理者シェル・自動バックアップ)
pwsh -NoProfile -File platforms/windows-11/keyboard/applyScancodeMap.ps1 -Restore <file>  # バックアップ復元 (管理者シェル)
pwsh -NoProfile -File platforms/windows-11/keyboard/applyScancodeMap.ps1 -Clear           # Scancode Map 削除・既定へ戻す (管理者シェル)
```

`Scancode Map` は Windows 起動時に読み込まれるため、`-Apply` / `-Restore` / `-Clear` 実行後は Windows を再起動する。`verify.ps1` は読み取り専用で `Scancode Map` のバイト列一致を検証する。

## Verify

```powershell
.\platforms\windows-11\verify.ps1
```

verifyは:

- Windows 11
- `mise bootstrap status --missing`
- best-effort desktop app inventory
- portable command capabilities
- Store apps / Notion MSIX
- Tailscale backend / WSL SSH Serve mapping
- Adobe/Cubase child apps
- keyboard Scancode Map (`onishiMap.psd1`)
- GitHub auth
- Git identity

を確認する。

## Snapshot

actual machineとの差分を調べる場合:

```powershell
.\platforms\windows-11\snapshot.ps1
```

snapshotはevidenceであり、検出した全appを自動的にdesired stateへ昇格させない。

## Secrets / authentication

password / token / API key / cookie / license secret / private keyはrepositoryへ保存しない。

portable secretはInfisicalがsource of truth。Tailscale provisioning の provider pointer / required key / forwarding contract は `tailscale.psd1` に置き、OAuth client secret value は Infisical だけに保持する。各サービスのinteractive login / licensingは必要に応じて実機で行う。

### PATH ownership

どの実行ファイルが選ばれるかは「どの経路で起動したか」で決まる。管理者は次の規則で割り当てる。

| 経路 | PATH の出どころ | 勝つ実行ファイル |
|---|---|---|
| `mise activate pwsh` 済みの shell | mise が install dir / shim を PATH 先頭へ差し込む | mise 管理のもの |
| 非 activation (`pwsh -NoProfile`、Scheduled Task、IDE、GUI 起動) | registry の Machine PATH → User PATH の順 | registry 上で先に並ぶもの |

- mise 管理のツールを activation なしで使う必要がある経路 (Scheduled Task など) は、`mise exec -- <tool>` か shim の絶対パス (`%LOCALAPPDATA%\mise\shims\<tool>.exe`) を使う。PATH の並びに依存しない。
- registry PATH に置く mise 由来の最小集合は `%LOCALAPPDATA%\mise\shims` だけ (User PATH)。mise の install dir は activation が差し込むもので、registry には置かない。mise の data dir の外にある Rust home (`%USERPROFILE%\.cargo\bin`) も registry PATH には置かない。
- Machine PATH は User PATH より先に評価される。従って `Program Files` 配下の vendor コピーは User PATH の shim より先に勝つ。User 側の編集では直せないため、`mise-path-ownership.ps1` で Machine PATH から冗長な entry を除去する (後述)。
- registry PATH を編集するときは、編集前の値 (Machine/User とも、展開前の生の値) を `%USERPROFILE%\.local\state\pc-setup\` に保存し、そのファイルに復旧コマンドを書き残す。
- 同名の重複のうち、mise が提供しないコマンドを含まない entry は除去対象。含む場合は保持し、各 installer のアンインストールで解消する:
  - `Program Files` の `node` (=`corepack` を含む)、`chocolatey\bin` (=`choco` / `sops` / `terraform` を含む)、`coreutils\bin` は保持。
  - `Program Files` の `gh` / `nvim` は mise が全コマンドを提供するため除去対象。
  - `%APPDATA%\npm` の `claude.cmd`、`%USERPROFILE%\.local\bin` の `claude.exe`、`%USERPROFILE%\.bun\bin`: ほかの npm / bun global package と同じディレクトリにあるため、PATH entry の削除では解消できない。個別に uninstall する場合は各 package manager の操作として別途行う。
  - `WindowsApps` (App execution alias) と `WinGet\Links`: GUI アプリや vendor updater が使う。WinGet の mise は `WinGet\Links\mise.exe` が symlink であり、ここから解決すると Windows の reparse point trust check に拒否されて `os error 448: untrusted mount point` で mise 管理 tool 全体が落ちる (SSH session で観測)。実体への hardlink (`%USERPROFILE%\.local\bin\mise.exe`) を `WinGet\Links` より前の PATH に置き、`mise` 本体を hardlink 経由で解決させる。`verify.ps1` は PATH で勝った mise が reparse point でないことを確認する。
- `verify.ps1` の "Tool ownership" は、activation 済み shell で mise が勝つこと (FAIL)、非 activation で mise の外に解決されるもの (FAIL、名前と解決先を列挙し `mise-path-ownership.ps1` を案内)、`mise which` が実在する binary を指すこと、version を確認する。shim だけが残って tool が宣言されていない orphan shim も WARN にする。

### PATH の一本化 (`mise-path-ownership.ps1`)

Machine PATH が User PATH より先に評価されるため、`Program Files` 配下の vendor コピーは mise shim に勝つ。`verify.ps1` はこれを FAIL として報告するが、修正手段が無かった。`platforms/windows-11/paths/misePathOwnership.ps1` がその修正を行う。

```powershell
pwsh -NoProfile -File platforms/windows-11/paths/misePathOwnership.ps1           # plan のみ (書き込みなし)
pwsh -NoProfile -File platforms/windows-11/paths/misePathOwnership.ps1 -Apply    # 管理者 shell で実行
pwsh -NoProfile -File platforms/windows-11/paths/misePathOwnership.ps1 -Restore <backup-file>
```

判定は `mise which <name>` を正本とする。あるディレクトリ内の全実行ファイルについて「mise が同名の実体を解決できるか」を調べ、全件が mise 提供なら `remove`、1 件でも mise 非提供なら `keep` として理由を表示する。`keep` の entry は、そのパッケージ固有の installer (winget / choco) でアンインストールするまで残す。

- 変更するのは **Machine PATH のみ**。User PATH、インストール済みプログラム、ディレクトリは消さない。
- 書き込み前に展開前の生値を `%USERPROFILE%\.local\state\pc-setup\machine-path-backup\machine-path-<timestamp>.txt` に保存する。`-Restore` はその値をそのまま書き戻す。
- 管理者権限が無い場合、`-Apply` は変更せず終了する。
- 変更は新規プロセスにのみ効く。既に起動済みの shell は古い PATH を保持し続けるため、PATH から外したコピーを解決しようとして失敗することがある。`-Apply` 後は新しいターミナルを開く。

### User PATH の収束 (`user-path.ps1`)

ADR-0021 は registry User PATH に置く mise 由来の entry を `%LOCALAPPDATA%\mise\shims` だけとし、旧 Rust home の `%USERPROFILE%\.cargo\bin` を外すことを要求する。`platforms/windows-11/paths/userPath.ps1` がその収束を行う。

```powershell
pwsh -NoProfile -File platforms/windows-11/paths/userPath.ps1           # plan のみ (書き込みなし)
pwsh -NoProfile -File platforms/windows-11/paths/userPath.ps1 -Apply    # HKCU のみ、昇格不要
pwsh -NoProfile -File platforms/windows-11/paths/userPath.ps1 -Restore <backup-file>
```

- 変更するのは **User PATH (HKCU) のみ**。展開後の完全一致で `.cargo\bin` entry を除去し、mise shims entry が無ければ末尾へ追加する。並び順は変えず、他の entry・ファイル・ディレクトリは触らない。
- Machine PATH は `mise-path-ownership.ps1` の担当であり、この script は触らない。
- 書き込み前に展開前の生値を `%LOCALAPPDATA%\pc-setup\user-path-backup\user-path-<timestamp>.txt` に保存する。registry の値 kind (REG_SZ / REG_EXPAND_SZ) は保持する。
- `bootstrap.ps1` と `converge.ps1` の両方から呼ばれ、再実行は冪等。`verify.ps1` は `.cargo\bin` 残存と shims entry 欠落を FAIL として報告する。

### 宣言済みツールの実行確認

`verify.ps1` は `Get-Command` による**解決**だけでなく、宣言済みツールを**実際に起動**して確認する。存在確認では検出できない破損があるため。

- 事例: `Get-Command devin` は成功したが `devin --version` は `the devin-win32-x64 package is not installed` で失敗した。mise の npm backend が作る `node_modules/.mise/<pkg>@<ver>` 配下の内部依存が完全でないと、この形で壊れる。
- 同じ壊れ方は devin 固有ではない。別ツールで内部依存ディレクトリを削除すると同じ失敗が再現し、`playwright` でも確認した。
- `mise install <tool>` はこれを修復しない ("already installed" と判断する)。修復は `mise install <key> --force` で行う。
- 失敗時は mise key と実行したコマンド、終了コード、出力の先頭を表示する。

### npm backend の linker (`~/.config/aube/config.toml`)

mise の `npm:` backend は embedded aube でinstallし、aubeの既定 (`nodeLinker = "isolated"`) は `node_modules` の依存をjunctionでlinkする。Windows RedirectionGuardはuserが作成したjunctionのtraversalを拒否するため、install自体は成功しても起動時にoptional dependencyを解決できず、次の形で壊れる。

- `devin --version` → `the devin-win32-x64 package is not installed`
- `dsh --version` → `Cannot find package '@deepseek-ai/dsh-app-boot'`

`scripts/toolchain/applyGlobalMise.ps1` はinstall前に `~/.config/aube/config.toml` のtop-level `nodeLinker` を `"hoisted"` に揃える (他settingは保持する)。hoisted linkerは実directoryを使うためjunctionを作らず、`npm.package_manager` をnpmへ切り替える場合と違ってaubeのsupply-chain checkを無効化しない。既存installは設定変更だけでは再linkされない (`mise install` は導入済みtoolを "already installed" と判定する) ため、applyはlinkerを書き換えたときだけ宣言済み `npm:` tool を `mise install --force` で作り直す。個別toolの修復だけが必要なら `mise install <key> --force` を実行する。

`~/.config/aube/config.toml` のpath解決は apply と verify が同じ helper (`Get-AubeConfigPath`) を使う。XDG_CONFIG_HOME があればそれを、無ければ user profile の `.config` を使う。

### Legacy `%USERPROFILE%\.rustup` / `%USERPROFILE%\.cargo` (removed; historical migration evidence)

以下は 2026-11-20 の移行時点の検証・復旧記録であり、現行の global Rust / cargo tool の導入要件ではない。通常の復旧・新規構築では [ADR-0031](../../docs/adr/ADR-0031.md) と [ADR-0021](../../docs/adr/ADR-0021.md) の有効範囲に従い、project-scoped Rust と現行 PATH / home 契約を維持する。

ADR-0015 / #150 は Rust と Cargo の home を `%LOCALAPPDATA%\mise\{rustup,cargo}` に移した。旧 `%USERPROFILE%\.rustup` と `%USERPROFILE%\.cargo` は移行後は参照されない (orphaned) ため、2026-11-20 に削除した (#206)。削除後も `rustc` / `cargo` / 全 `cargo:` tool が新 home だけで動作することを確認済み。

削除の前提として次を確認した:

1. `mise exec -- rustc --version` と `mise exec -- cargo --version` が通り、`mise exec -- printenv RUSTUP_HOME CARGO_HOME` が `%LOCALAPPDATA%\mise\...` を返す。
2. `mise ls --current` で宣言済みの `cargo:` tool が 1 つも `missing` でない。
3. 旧 `.cargo\bin` が User / Machine どちらの registry PATH にも無い。
4. `~/.config/mise/config.toml` に旧 home への参照が無い。
5. バックアップを `robocopy /E` で取得し、ファイル数が一致することを確認してから削除した。

バックアップは `%USERPROFILE%\.local\state\pc-setup\legacy-rust-<timestamp>\` に置く。復旧はその `.rustup` / `.cargo` を `%USERPROFILE%` へ `robocopy /E` で戻し、必要なら `.cargo\bin` を User PATH へ戻す。

`verify.ps1` は旧 home が再び現れた場合に WARN で報告する (FAIL にはしない。別 machine で意図的に残す判断を妨げないため)。

## TanStack Source

必要な場合だけ共通 global apply の後に `node scripts/toolchain/forge/sourceCli.mjs apply` を実行する。[署名・更新・復旧と任意の認証手順](../../docs/adr/ADR-0040.md)を参照。
