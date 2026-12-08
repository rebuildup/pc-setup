# pc-setup

自分の開発マシンをOSごとに再現するための personal environment source of truth。

目的は「各OSのpackage managerを覚えること」ではなく、fresh machineから最短のentrypointで普段の開発環境を再現すること。

## Setup

### NixOS / NixOS-WSL

NixOSだけはmachine stateをNixで管理する。

fresh NixOS / NixOS-WSL では `nix-command` / `flakes` がまだ無効な場合があるため、初回 entrypoint は experimental features をその invocation だけ有効化して実行する。

```bash
nix --extra-experimental-features 'nix-command flakes' \
  run --no-write-lock-file 'github:rebuildup/pc-setup?dir=platforms/nixos'
```

`--extra-experimental-features` は feature list を1つの引数として受け取るため、`'nix-command flakes'` は引用符でまとめる。`--extra-experimental-features nix-command flakes` と書くと `flakes` が別引数として解釈され、Flakes は有効にならない。

remote bootstrap Flake 自体には `flake.lock` を置いていない。GitHub の remote flake は read-only なので、初回 bootstrap では `--no-write-lock-file` を付け、解決した input lock をその場限りで使用する。exact input revision は actual host 側の concrete `flake.lock` が所有する。

pc-setup の NixOS system profile 適用後は `nix-command` / `flakes` が恒久的に有効になる。ただし remote bootstrap を再実行する場合は `--no-write-lock-file` は引き続き必要。

Flake / Home Managerがsystem/build packageのcanonical sourceです。portableなユーザーCLIは他OSと同じ `mise.global.toml` を使いますが、NixOS bootstrapでは bare host の dynamic linker に依存しないよう、mise install を一時的な FHS compatibility environment 内で実行します。既存の配備用 checkout がある場合も `PC_SETUP_REF` へ fast-forward only で同期してから適用します。source compile のNixOS自動fallbackは使わず、bootstrap中だけ `MISE_ALL_COMPILE=0` としてprebuilt artifactを利用します。

NixOS bootstrap は install 済み CLI を bare PATH へ直接出さず、persistent FHS wrapper baseline を `~/.local/state/pc-setup/nix-user-baseline` に構築する。通常 shell の `claude` / `opencode` / `node` 等は、その wrapper から FHS 内の `mise exec` を呼ぶため、system profile 適用前でも generic Linux binary を実行できる。project-local mise config も同じ wrapper から解決する。

pc-setup のNixOS system profileは引き続き `programs.nix-ld.enable = true` を有効化する。global `LD_LIBRARY_PATH` は設定しない。

### Ubuntu / Linux

```bash
curl -fsSL https://raw.githubusercontent.com/rebuildup/pc-setup/main/bootstrap.sh | bash
```

pipe経由で起動しても、controlling TTYがある場合は後段のGitHub / Infisical等のinteractive authenticationへ `/dev/tty` を引き継ぐ。headless環境ではTTYを捏造せずnon-interactiveのままfail-fastする。

### macOS

```bash
curl -fsSL https://raw.githubusercontent.com/rebuildup/pc-setup/main/bootstrap.sh | bash
```

fresh macOSでGitがまだ使えない場合はApple Command Line Toolsの導入が先に必要になる。bootstrapが検出して案内する。

### Windows 11

PowerShell:

```powershell
irm https://raw.githubusercontent.com/rebuildup/pc-setup/main/bootstrap.ps1 | iex
```

WinGet経由でGitとmiseを用意し、その後のdesired stateをmiseへ委譲する。

## Bootstrap model

NixOS以外はmiseを共通orchestratorとして使う。

```text
fresh machine
  -> minimal Git + mise
  -> mise bootstrap
     -> host packages / GUI apps
     -> ~/.dotfiles checkout
     -> portable dev tools
     -> dotfiles bootstrap/auth
     -> verify
```

root `mise.toml` がmachine orchestration、`mise.global.toml` がportableなmachine-global CLI defaultsのSoTです。

### `mise.global.toml` `[tools]`

OSに依存しにくい開発CLI/runtimeは一度だけ宣言する。

現行の管理対象・バージョン・OS 条件は [`mise.global.toml`](./mise.global.toml) を参照する。管理範囲・binary-first・残存ランタイムの判断は [ADR-0031](./docs/adr/ADR-0031.md) が所有する。

AWS CLI / Google Cloud CLI は必要なホストだけに導入する任意機能です。Supabase CLI は各プロジェクトの `mise.toml`、Playwright は各プロジェクトの依存管理で版を指定します。CLIの導入範囲と認証アカウントの範囲は別の判断です。詳細は [ADR-0029](./docs/adr/ADR-0029.md)。

Open Code Review は npm trust policy を迂回せず、公式 `alibaba/open-code-review` GitHub Release のplatform binaryをmiseから導入する。詳細は [ADR-0007](./docs/adr/ADR-0007.md) を参照。

Vercel CLI は npm の trust policy を通らないため baseline に含めない。必要なマシンは project 側で導入する。詳細は [ADR-0023](./docs/adr/ADR-0023.md) を参照。

#### skill-graph: 公開版と候補版

`skill-graph` は managed な **公開版**（この lock が指す版）を解決します ✔。
未公開の候補版を実機で試す必要があるときは、managed lock を触らず
`scripts/skill-graph-candidate.sh` が **別パス** へ digest 検証付きで導入します ✔。
publish 済みと主張するものはなく ✔、候補版の artifact は freeze が記録した
sha256 と一致するものだけ受け入れます ✔。導入先のパスを `SKILL_GRAPH_BIN` に
渡すと、その runtime が候補版の binary を使います ✔。

```sh
scripts/skill-graph-candidate.sh --manifest <freeze-manifest.json> \
  --artifact <tarball> --target <triple> --version <X.Y.Z>
# -> ~/.local/state/pc-setup/skill-graph-candidate/<version>/skill-graph
```

検証は呼び出し元の digest ではなく **freeze manifest** に対して行います ✔。
manifest がその target の release artifact を名指し ✔、ファイルがその digest と
一致 ✔、展開された binary が実行可能で ✔、期待した版を報告 ✔ します。
導入は staging してから移動 ✔ なので ✔、途中で失敗してもそれまでの候補は残り ✔、
同じ展開を二度行っても **導入済み binary の digest** で同一判定 ✔ するので ✔、
再展開されません ✔。

なお `~/.config/mise/config.local.toml` の **local pin** は managed な解決を
上書きします ✔。runtime が実際に使うのは登録が指す binary だけなので ✔、pin が
古い版を固定していると hook は古い版で動き ✔、更新のたびに，就需要版を
指し直す必要があります ✔。

`mise.global.toml` は `~/.config/mise/config.toml` として適用されます。project固有versionは各projectの `mise.toml` / Flake / toolchain file等が上書きします。Rust は machine-global に置かず (ADR-0031)、project の `rust-toolchain.toml` / `mise.toml` が toolchain を宣言します。mise は `idiomatic_version_file_enable_tools = ["rust"]` で `rust-toolchain.toml` を読みます。

### Continuous update train

machine-global tool の rolling update は各マシンが独立に upstream を解決せず、pc-setup が一度だけ解決・検証して採用します。

```text
desired policy   mise.global.toml
        ↓ daily resolution
adopted state    mise.global.lock
        ↓ locked reconciliation
installed state  each machine
```

`latest` / `stable` は rolling policy のまま維持し、`node = "24"` のような bounded selector はその範囲内で最新へ追従します。GitHub Actions の continuous update train は毎日 `mise lock --global --bump` 相当を実行し、Linux x64 / Windows x64 / macOS x64 / macOS arm64 の adopted state を更新します。

差分がある場合だけ automation PR を作り、同じ head SHA に対する repository CI が成功した場合に限って merge commit で自動採用します。失敗時は `main` を進めず、PR を調査 evidence として残します。通常の source/policy 変更は引き続き release branch workflow を通します。

machine 側は committed lockfile が存在する場合、strict locked install で adopted state へ収束します。各 tool 自身の update notification は、pc-setup が update ownership を持ち、かつ vendor が公式の disable 手段を提供している場合だけ抑制します。

### mise `[bootstrap.packages]`

OS固有package/applicationはnative package managerを使うが、人間が直接package一覧を実行しない。

- Ubuntu: APT
- macOS: mise built-in Homebrew formula/cask backend
- Windows: WinGet

Desktop applications that are genuinely machine-global are also part of the baseline. Windows currently includes VS Code, Linear, and Notion; macOS candidate state contains their Homebrew cask equivalents. WSL does not install duplicate Linux GUI copies.

HomebrewはmacOS setupのentrypointではなくbackendの1つ。

## dotfiles / secrets

miseは `rebuildup/dotfiles` を:

```text
~/.dotfiles
```

へcloneする。

Unixではportable tool installation後に:

```bash
~/.dotfiles/script/bootstrap
```

を実行し、以下を引き継ぐ。

- Git identity
- GitHub authentication
- Infisical authentication
- private agent-config submodules
- user-level symlink configuration

Secret valuesはpc-setupへ保存しない。portable secretのsource of truthはInfisical。

### Unattended Infisical auth (devices sync)

Scheduler-driven converge runs `devices sync`, which reads `/devices` secrets from the self-hosted Infisical instance. An interactive `infisical login` session cannot be renewed by a scheduler, so each device may instead carry a least-privilege Machine Identity (Universal Auth) scoped to read access on the dotfiles project `/devices` path only.

Provisioning (human step, requires Infisical admin):

1. In Infisical, create a Machine Identity with Universal Auth for the device, granting read access to project `d4c2fc09-a923-4a38-9cf4-b51769aadb76`, environment `dev`, path `/devices`.
2. On the device, write the credentials to the machine-local file `~/.config/infisical/machine-identity.env` (`%USERPROFILE%\.config\infisical\machine-identity.env` on Windows) with mode `600`:

   ```sh
   INFISICAL_UNIVERSAL_AUTH_CLIENT_ID=...
   INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET=...
   ```

   The converge loads this file only for the `devices-sync` step, never logs its values, and falls back to the ambient user session when the file is absent. Override the path with `PC_SETUP_SECRETS_ENV_FILE`. Do not commit the file or place it under any dotfiles-managed path.

   Persisting the client secret in a machine-local file is a deliberate exception to the no-persisted-credentials rule; the boundary and rationale are recorded in [ADR-0033](docs/adr/ADR-0033.md).

Windows nativeのdotfiles symlinkはcross-platform adapterが完成するまで自動適用しない。Windows machine setup自体はmiseで進め、user-level agent configは当面WSL側をcanonicalとする。

## Platform state

| Platform | Machine bootstrap | Status |
| --- | --- | --- |
| Ubuntu / WSL2 | mise + APT | Active |
| NixOS / NixOS-WSL | Flake + Home Manager | Active |
| Windows 11 | mise + WinGet | Active / native dotfiles linking pending |
| macOS | mise + Homebrew backend | Active / GUI candidate reconciliation ongoing |

Platform固有のmanual boundary / verificationは各directoryに残す。

```text
platforms/
  ubuntu-wsl/
  nixos/
  windows-11/
  macos/
docs/
  adr/
  plans/
```

## Managed checkout

通常の remote bootstrap は Unix / NixOS では `~/.local/share/pc-setup/deploy`、Windows では `%LOCALAPPDATA%\pc-setup\deploy` を使う。定期配備と同じ管理領域で、`PC_SETUP_DEPLOY_DIR` で変更できる。一般の開発領域を自動生成しない。非 main の候補を適用する場合は別の `PC_SETUP_DIR` を明示する。旧 checkout は自動移動・削除しない。配置規則は [ADR-0016](docs/adr/ADR-0016.md) を参照。

## Existing checkout

repositoryをすでにcloneしている場合はrootから:

Unix:

```bash
./bootstrap.sh
```

Windows:

```powershell
.\bootstrap.ps1
```

root `mise.toml` がhost packages/reposを適用し、`scripts/apply-global-mise.*` が `mise.global.toml` をmachine-global configとして適用します。

## Verification

共通setup後もplatform固有verifyを実行する。

Ubuntu / WSL:

```bash
./platforms/ubuntu-wsl/verify.sh
```

NixOS:

```bash
./platforms/nixos/verify.sh
```

macOS:

```bash
./platforms/macos/verify.sh
```

Windows:

```powershell
.\platforms\windows-11\verify.ps1
```

bootstrapが終了したことと、desired stateを満たしていることは別。verifyを通してsetup完了とする。

## Principles

- setup entrypointを短く保つ
- portable tool inventoryをOSごとに重複させない
- host package managerはmiseのbackendとして利用する
- NixOSではNixをmachine stateのSoTとして維持する
- credentials / token / private keyをrepositoryへ保存しない
- project-specific dependencyをmachine-wide baselineへ集約しない
- actual machineとの差異はverify/snapshotで検出する
- automationが壊れた場合でもREADME/ADRから復旧可能にする

## Decisions

- [ADR-0001](./docs/adr/ADR-0001.md) — personal environment source of truth
- [ADR-0002](./docs/adr/ADR-0002.md) — historical Ubuntu/WSL installation-channel decision
- [ADR-0006](./docs/adr/ADR-0006.md) — mise cross-platform bootstrap orchestrator
- [ADR-0007](./docs/adr/ADR-0007.md) — Open Code Review verified GitHub Release channel
- [ADR-0010](./docs/adr/ADR-0010.md) — machine-global tools continuous update train
- [ADR-0012](./docs/adr/ADR-0012.md) — macOS hidutil keyboard baseline

## Development

このリポジトリの変更には [release-driven プロファイル](organization/profiles/release-driven-solo.md) を適用する。

```bash
./scripts/ci.sh
```
