# macOS

実機Macで観測・採用したmacOS desired state。

共通CLI/runtimeはroot `mise.toml` / `mise.global.toml` が所有し、このdirectoryはmacOS固有の設定、manual boundary、verificationを所有する。

## Keyboard baseline

低レイヤーの1:1配列変換はmacOS標準の `hidutil` で大西配列へ変換する。

canonical mapping:

```text
physical: Q W E R T  Y U I O P
output:   Q L U , .  F W R Y P

physical: A S D F G  H J K L ;
output:   E I A O -  K T N S H

physical: Z X C V B  N M , . /
output:   Z X C V ;  G D M J B

physical - -> /
```

特に `G -> -`、`- -> /`、`/ -> B` は独立した1:1 mappingであり、変換を再帰適用しない。

高度なtap-hold、layer、shortcut等はこのbaselineへ含めず、kanata導入時に上位layerとして扱う。

### Apply

```bash
./platforms/macos/install-keyboard.sh
```

installerはsystem-wideに次を配置する。

- `/usr/local/libexec/pc-setup/macos-keyboard/apply-onishi.sh`
- `/usr/local/libexec/pc-setup/macos-keyboard/onishi.json`
- `/Library/LaunchDaemons/dev.rebuildup.pc-setup.onishiKeymap.plist`

LaunchDaemonはmacOS起動時にrootでmappingを適用し、収束後も常駐して状態を監視し続ける。これはログイン後だけ動くLaunchAgentではなく、macOSのloginwindow入力受付より前に登録されるsystem serviceとして扱う。launchdはplistのジョブ起動順を厳密に保証しないため、loginwindowがmapping適用より先に進む経路は残る;詳細は [Login screen boundary](#login-screen-boundary) を参照。

installerはhelperを配置した後にLaunchDaemonを再登録する。順序を逆にすると、再登録したjobはディスク上にあるhelperを読み込むため、配置済みの新しいhelperではなく古いhelperが動き続ける。

Karabiner DriverKit virtual keyboardはkanataの再起動のたびに再登録され、そのたびに大西mappingも復活する。helperは常駐してこのdriftを修復するので、installerから `apply-onishi.sh` を直接実行しない。helperは常駐jobなので終了せず、installerをblockする。

手動での状態確認:

```bash
launchctl print system/dev.rebuildup.pc-setup.onishi-keymap
hidutil property --matching '{"VendorID":0x16c0,"ProductID":0x27db}' --get "UserKeyMapping" | grep -c 'Src ='
tail -5 /var/log/pc-setup-onishi.log
```

2つ目の出力が `0` であることと、`state = running` であることが期待値。

### Login screen boundary

`hidutil` のmapping自体は全ユーザーに適用されるため、通常のmacOS loginwindowでsystem LaunchDaemonから適用されることを意図している。ただしlaunchdはplistのジョブ起動順を保証しないため、loginwindowがmapping適用より先に入力受付を始める経路は残る。login screenでUS ANSI配列が出る場合はhelperの状態を確認し、必要ならinstallerを再実行する。

ただしFileVaultが有効なcold boot直後のpassword画面はmacOSのuserlandではなくPreboot環境で動く。その段階では `launchd` / `hidutil` / Kanata はまだ起動していないため、このrepositoryの仕組みではカスタマイズできない。

確認:

```bash
fdesetup status
launchctl print system/dev.rebuildup.pc-setup.onishi-keymap
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6,"Transport":"FIFO"}' --get "UserKeyMapping" | grep -c 'Src ='
```

一時的にQWERTYへ戻す:

```bash
hidutil property --set '{"UserKeyMapping":[]}'
```

次回macOS起動またはinstaller再実行でdesired mappingへ戻る。

## Kanata custom layer

F1でのOnishi/QWERTY切替、Caps extra layer等は `platforms/macos/kanata` が所有する。

```bash
./platforms/macos/kanata/install.sh
./platforms/macos/kanata/verify.sh
```

KanataとKarabiner VirtualHID daemonはsystem LaunchDaemonとして起動する。詳細とTCC permission boundaryは [kanata/README.md](./kanata/README.md) を参照。

## WizTreeMac

[WizTreeMac](https://diskanalyzer.com/wiztreemac-vs-wiztree) は、macOS でディスク使用量を調査するために採用する GUI アプリ。Windows の WizTree に対応する公式 macOS 版である（[ADR-0022](../../docs/adr/ADR-0022.md)）。

`mise.global.toml` の `brew-cask:antibodysw/tap/wiztree` を、macOS 限定の machine-global desired state として管理する。配布元が公開する Homebrew Tap `antibodysw/tap` の cask が、公式 `diskanalyzer.com` の DMG を検証して配置する。独立した `brew install` は canonical setup ではない。

```bash
mise bootstrap packages apply
mise bootstrap packages status --json  # 未導入・不一致を確認
test -d /Applications/WizTreeMac.app
open -a WizTreeMac
```

### 手動の権限設定

初回起動後、保護されたディレクトリまでスキャンする場合は **システム設定 → プライバシーとセキュリティ → フルディスクアクセス** で WizTreeMac を許可する。システム全体の root 権限が必要な場合は、アプリの Scan ボタンのドロップダウンから **Restart as Administrator** を選ぶ。両者は別の権限であり、bootstrap や CI から自動承認しない。

インストール済みの `.app` を確認してもフルディスクアクセスの承認は証明できない。実機で保護領域のスキャンを実行して確認する。

- 配布元: https://diskanalyzer.com/download
- Homebrew Tap: https://github.com/antibodysw/homebrew-tap
- mise cask backend: https://mise.jdx.dev/bootstrap/packages/brew-cask.html

## Orca

[Orca](https://github.com/stablyai/orca) は、並列に動かすエージェントの worktree と terminal をまとめて扱う任意の GUI frontend である（[ADR-0014](../../docs/adr/ADR-0014.md)）。`mise bootstrap packages apply` が Homebrew cask で導入する。

worktree の作成・削除時の処理は、各 project の `mise run worktree:setup` / `worktree:teardown` が持つ。Orca と Worktrunk はどちらもそれを呼ぶだけなので、Orca がなくても同じ状態を作れる。

### 初回設定（手動）

Orca の設定は Orca 自身の profile state に保存され、pc-setup は書き換えない。初回起動後に次を設定する。

1. **Settings → General → Workspace** で、外部の worktree を表示する。Worktrunk や plain git で作った worktree が sidebar に出る。
2. **Settings → Agents** の Skill は、Orca の updater に任せる。Orca の Skill stub を project の `skills-lock.json` や dotfiles に入れない。
3. Orca から worktree を作る場合は、**Advanced** で branch 名を Issue 番号にする。

## Containers (Colima)

コンテナ実行は Docker Desktop ではなく [Colima](https://github.com/abiosoft/colima) で構成する ([ADR-0013](../../docs/adr/ADR-0013.md))。
`colima` / `docker` / `docker-compose` / `docker-buildx` / `docker-credential-helper` / `ffmpeg` と GUI アプリは `mise.global.toml` の `[bootstrap.packages]` に `os = "macos"` 付きで宣言され、`mise bootstrap packages apply` が導入する。OS 条件がないと Windows / Linux の bootstrap まで Homebrew cask を解こうとするため、条件は必須である。

Docker Desktop は使用しない。GUI と常駐サービスが不要で、エージェントは CLI だけで完結でき、コンテナのデータは Apple Virtualization.framework 上の仮想機に分離される。registry 認証も Docker Desktop に依存しない。Docker Desktop は `docker-credential-osxkeychain` を同梱し、アンインストールで消えても `~/.docker/config.json` の `credsStore` は残すため、その状態では `docker pull` が credential helper の不足で失敗する。`brew:docker-credential-helper` が同じ Keychain backed helper を提供する。

### 初回セットアップ

```bash
mise bootstrap packages apply
./platforms/macos/containers/install.sh
```

`install.sh` は次を収束させる。

- `~/.docker/cli-plugins` への `docker-compose` / `docker-buildx` リンク。壊れたリンクは検出して張り替え、正常なリンクと他人の実体ファイルは触らない
- `colima` Docker Context の存在確認
- VM が無ければ次の設定で作成する

```text
runtime: docker / vm-type: vz (Apple Virtualization.framework) / mount-type: virtiofs
cpus: 4 / memory: 4GiB / disk: 60GiB / arch: host に追従
```

Apple Silicon でも Intel でも同じ手順で、Homebrew の prefix は mise に問い合わせて解決するので `/opt/homebrew` を前提にしない。サイズは `PC_SETUP_COLIMA_CPUS` / `PC_SETUP_COLIMA_MEMORY` / `PC_SETUP_COLIMA_DISK` で上書きできる。

既存 VM は削除・再作成・サイズ変更しない。設定が desired と異なる場合は差分を表示するだけなので、変更するかどうかは人が決める。

```bash
colima start --cpus 8 --memory 8 --disk 100   # 明示的に変更する場合のみ
```

`colima delete` やデータ初期化を伴う操作は repository の script からは行わない。

### 起動と停止

Colima は常時起動しなくてよい。必要なときだけ起動する。

```bash
./platforms/macos/containers/control.sh start   # 起動 (登録済み設定のまま)
./platforms/macos/containers/control.sh stop    # 停止 (イメージとボリュームは残る)
./platforms/macos/containers/control.sh status  # VM と docker 接続の確認
```

launchd の常駐 service は作らない。VM 未作成の状態で `start` しないこと: `colima` 自身の既定値で VM が作られ、desired 設定とずれる。その場合は `install.sh` を先に実行する。

### Docker Context

Docker Context は `colima` を利用する。`colima start` が context を登録し、active にする。

- `DOCKER_HOST` をグローバルに固定しない。shell 起動ごとに別の daemon を指す状態になり、解消が難しい
- repository の script は既存の Docker Context を切り替えない。切り替えたい場合のみ `docker context use colima` を手動で実行する

```bash
docker context ls
docker info
```

### エージェントからの利用

Codex / Claude Code / Pi などのコーディングエージェントは、そのまま `docker` コマンドを使える。

1. `./platforms/macos/containers/control.sh status` で VM の状態を確認する
2. stopped なら `./platforms/macos/containers/control.sh start`
3. `docker ps` / `docker compose ...` を通常どおり実行する

VM を停止したまま `docker` を実行すると `Cannot connect to the Docker daemon` になる。これは環境未構築ではなく停止状態なので、`start` で復旧する。エージェントは VM の削除・再作成・サイズ変更を行わず、差分が見つかったら報告して判断を仰ぐ。

### トラブルシューティング

| 症状 | 原因 | 対処 |
| --- | --- | --- |
| `Cannot connect to the Docker daemon` | VM が停止している | `./platforms/macos/containers/control.sh start` |
| `docker: 'compose' is not a docker command` | プラグインが未リンク、またはリンクが壊れている | `./platforms/macos/containers/install.sh` を再実行する |
| `error getting credentials - docker-credential-osxkeychain not found` | Docker Desktop 削除の残骸 (`credsStore` のみ残っている) | `mise bootstrap packages apply` で `brew:docker-credential-helper` を入れる |
| 既存 VM の設定が desired と違う | 手動で変更したか、古い設定のまま | 差分は `install.sh` / `verify.sh` が報告する。変更する場合のみ `colima start --cpus ... --memory ... --disk ...` |
| `colima start` が古い既定値で VM を作ってしまった | VM 未作成のまま `start` した | 誤作成した profile は人が判断して `colima delete` する。repository の script は削除しない |

### Verification

```bash
./platforms/macos/containers/verify.sh
./platforms/macos/containers/verify.sh --smoke   # コンテナを1回実行する (Docker Hub から pull)
```

verify は mise 設定の読み込みと OS 条件、`colima` / `docker` / compose / buildx / `ffmpeg`、Docker Context、VM 設定を確認する。VM を起動することはなく、停止中は「作成済みだが停止中」と未構築を区別して報告し、daemon に依存する項目だけを skip する。`--smoke` は VM が起動中のときだけ有効。

## Rex

[Rex](https://www.superlogical.com/rex) は agent execution runtime の macOS 側 desired state。beta 期間中は Homebrew cask / pkg installer がなく、公式配布は公証済み DMG のみ。`platforms/macos/install-rex.sh`(`scripts/apply-platform.sh` から bootstrap 時に実行)が preview channel の `latest.dmg` を取得し、`/Applications`(書き込めない場合は `~/Applications`)へ app bundle を配置する。同一 version/build なら copy を skip するため再実行可能。

```bash
./platforms/macos/install-rex.sh
ls -d /Applications/Rex*.app "$HOME"/Applications/Rex*.app
```

macOS app は自身の local Rex server を内包するため追加の server 設定は不要。agent連携は app 内コマンドパレットまたは `rex skill setup` で行う(手動)。channel / pin 判断は [`ADR-0026`](../../docs/adr/ADR-0026.md) を参照。

## Cua Driver

[Cua Driver](https://cua.ai/docs/cua-driver) は native GUI の非干渉デバッグ経路として採用する唯一の driver(pc-setup#480、aude-skills#263 の境界に従う)。mise registry に backend はないため、`platforms/macos/install-cuadriver.sh`(`scripts/apply-platform.sh` から bootstrap 時に実行)が公式 standalone installer を `cua_driver_version` pin で呼ぶ。installer は GitHub release を SHA256SUMS(cosign があれば Sigstore bundle も)で検証し、`CuaDriver.app` を `/Applications` へ配置して `~/.local/bin/cua-driver` を app bundle 内 binary へ symlink する。version は installer 側で atomic に stage され、直近5世代が `~/.cua-driver` に残る。

```bash
./platforms/macos/install-cuadriver.sh
~/.local/bin/cua-driver --version
~/.local/bin/cua-driver doctor
```

bootstrap は `--no-connect --no-test --no-modify-path` で実行する。つまり agent への skill link / MCP 登録(`cua-driver connect` / `skills install`)と macOS TCC grant(Accessibility / Screen Recording)は bootstrap では行わない。これらは harness ごとの明示的な判断と owner 承認が必要な操作であり、`verify.sh` は version の一致を検査した上で permission 状態を報告するだけで、未付与を失敗とはしない。SSH の非対話 shell でも CLI を解決できるよう、`~/.zshenv` が `~/.local/bin` を PATH に含める(.zprofile は login shell にしか効かない)。

### Admitted debug route: cuavisor

native GUI の debug/検証で Cua Driver を使う場合、raw `cua-driver` を直接呼ばず `cuavisor`(`platforms/macos/install-cuavisor.sh` が `~/.local/bin/cuavisor` へ導入)を経由する。cuavisor は debug-execution の hard-timeout admission contract を実装した executor で、observe 系 read-only コマンドと fixture 束縛の最小 action class だけを allowlist し、それ以外(`call` の type/run_*/launch/recording、`serve`/`mcp`/`connect`、権限・更新・設定変更、pixel 座標・キーボード注入・foreground fallback)を実行前に拒否する。全実行に monotonic deadline(既定30s、上限300s)を課し、超過時は process group へ SIGKILL して残留を検証した上で `~/.local/state/pc-setup/cuavisor/runs/` へ JSON record を残す。

```bash
cuavisor call list_apps
cuavisor --timeout 10 call get_window_state --args '{...}'
cuavisor owned list_apps '{"...": ...}'   # owned mcp --direct runtime 上で1回だけ observe tool を実行
cuavisor --print-route   # 機械可読 route record
```

2 つの route がある。`call`/subcommand 系は共有 daemon 経由の CLI route で、CLI client は process group で kill できるが daemon は per-run containment の外にある(macOS に非特権の Job Object/cgroup 相当がない)。`owned` は `cua-driver mcp --direct` を spawn して runtime 全体を process group 内に収め、応答後に必ず terminate する owned-runtime route で、hard-timeout 契約の「独立所有・bounded service route」に構造的に適合する。

**action class(fixture 束縛 + config 宣言 target)**: `owned` mode では `click` と `run_steps` を 2 系統の binding で admit する。いずれも live process への再検証を実行毎に行い、binding 無し・不一致の action は全て deny。

1. **fixture 束縛(認定専用)**: 環境変数 `CUAVISOR_ACTION_PID` / `CUAVISOR_ACTION_COMM`(任意で `CUAVISOR_ACTION_WINDOW`)で起動中 fixture process に束縛。`cuavisor-qualify.sh` が使う ephemeral 経路。
2. **config 宣言 target(#501)**: 環境変数 `CUAVISOR_ACTION_TARGET=<name>` が `targets.json` の entry を指す。既定 path は `~/.config/cuavisor/targets.json`(`CUAVISOR_TARGETS` で差し替え可)。schema: `{"version":1,"targets":[{"name":"...","match":{"comm":"/absolute/path"},"pid":12345,"window_id":42,"bundle_id":"com.example.app","tools":["click","set_value","run_steps"],"approved_by":"owner","approved_at":"2026-01-01","note":"..."}]}` — `match.comm` は絶対パス必須、`pid`/`window_id`/`bundle_id` は任意 pin、`tools` は target 毎の部分集合(`click`/`set_value`/`run_steps`、`set_value` は batch step tool としてのみ有効)。宣言された pin は全て live process に対して実行毎に再検証され、`pid` 未指定なら comm 一致 process が一意の時だけ解決する。file が無い・壊れている・entry が不正なら config target は 0 件 admit(fail closed)。**実 app を対象にするには owner が targets.json に entry を追加する明示承認が前提**で、cuavisor は対象の拡大を自分では行わない。

引数は tool 毎の allowlist(`x`/`y` 座標、`delivery_mode`、`foreground_fallback`、`app`/`window` 名指し targeting、その他の action tool は全て拒否)に制限する。`run_steps` は batch 全 step が `click`/`set_value` のみ・最大8 step・各 step が同じ binding を満たし、config target では step tool 毎に `tools` subset も満たす場合だけ admit する — observe→act を同一 owned session で行うための bounded batch であり、opaque script 実行ではない。`set_value` は直接 `owned` では admit せず batch step 経由のみ(単発 call では snapshot token が session 境界で必ず stale になるため)。raw `cua-driver` の直接実行を技術的に禁止する機構はまだないため、admission は entrypoint 規約として運用する。

observe+action route の再現可能な認定 check として `platforms/macos/cuavisor-qualify.sh` がある。accessory policy の fixture(focus を奪わない window、button + text field)を `.tmp/` に build・起動し、owned runtime 経由で window 列挙・AX tree 取得・binding なし action の deny・`run_steps` による fixture button click と text field `set_value`、config 宣言 target 経由の admit/deny(未宣言 name・tools subset 外 step・pid/comm 不一致)、同一 session の事後条件確認を検証した後、process/window の residual zero を確認して PASS を返す。fixture は実ユーザー app に触れない。

## Verification

```bash
./platforms/macos/verify.sh
./platforms/macos/kanata/verify.sh
./platforms/macos/containers/verify.sh
```

`verify.sh` は Onishi LaunchDaemon の確認に `sudo launchctl print` を使う。`install-keyboard.sh` が `/etc/sudoers.d/pc-setup-verify` へ完全一致の NOPASSWD エントリを配置するため、converge LaunchAgent の非対話実行でもパスワードなしで完走する(ADR-0024)。sudoers エントリがない環境では手動実行時のパスワードプロンプトが必要。

GUI application inventoryは実機利用に応じて `plans` から段階的に昇格する。platformがActiveであることはcandidate GUI一覧をすべて採用したことを意味しない。
