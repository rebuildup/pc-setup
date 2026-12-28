# Ubuntu / WSL setup

Ubuntu on WSL2 is an active development platform.

The machine baseline is now applied through the root mise bootstrap rather than a long Ubuntu-specific installer.

## Fresh setup

From a fresh Ubuntu/WSL distribution:

```bash
curl -fsSL https://raw.githubusercontent.com/rebuildup/pc-setup/main/bootstrap.sh | bash && source ~/.bashrc
```

That entrypoint installs only the prerequisites needed to start mise, then mise applies the repository desired state. The final `source ~/.bashrc` runs in the calling shell, so mise-managed commands such as `claude` are available immediately after the one-liner returns. A child bootstrap process cannot mutate its parent shell's `PATH` by itself.

Before mise applies the Ubuntu host package inventory, the bootstrap refreshes APT metadata and idempotently enables Ubuntu's `universe` component. This makes fresh/minimal Ubuntu and WSL images converge even when packages such as Clang, LLDB, Ninja, Git LFS, `tree`, or Python venv support are not initially visible to APT.

When launched through `curl | bash`, the root bootstrap reconnects mise/dotfiles bootstrap stdin to `/dev/tty` when a controlling terminal exists, so fresh-machine GitHub and self-hosted Infisical authentication remain interactive.

When working from an existing pc-setup checkout:

```bash
./bootstrap.sh
source ~/.bashrc
```

The compatibility platform entrypoint delegates to the same root flow:

```bash
./platforms/ubuntu-wsl/bootstrap.sh
```

## What happens

The bootstrap converges the machine in this order:

```text
minimal Git + mise
  -> Ubuntu host/build packages through APT
  -> ~/.dotfiles checkout
  -> portable development tools through mise
  -> dotfiles bootstrap
  -> verification
```

Host packages include the native build foundation such as:

- Git / Git LFS
- CA certificates / curl / wget
- build-essential / pkg-config / OpenSSL headers
- CMake / Ninja / Clang / LLDB
- archive/sync utilities
- Python venv support
- OpenSSH client

Portable developer tools and their versions are declared in [`mise.global.toml`](../../.mise.global.toml), applied as the user's global mise config by the managed deployment ([ADR-0016](../../docs/adr/ADR-0016.md)). Rust is project-scoped; the ownership and binary-first policy is defined by [ADR-0031](../../docs/adr/ADR-0031.md).

AWS / Google Cloud は使うホストの任意機能、Supabase / Playwright は各プロジェクト側のバージョン管理対象です。CLIの有無は共通bootstrapの成否に含めません（[ADR-0029](../../docs/adr/ADR-0029.md)）。

The Ubuntu bootstrap does not duplicate installation logic for those tools.

## Rex

Rex (https://www.superlogical.com/rex) is the second agent execution runtime baseline. mise has no Rex backend, so `platforms/ubuntu-wsl/rex/install.sh` — invoked from `scripts/apply-platform.sh` during bootstrap — installs it through the official installer:

```bash
curl -fsSL https://pkgs.superlogical.com/rex/install.sh | sh -s -- --user --channel preview
```

`--user` needs no sudo and only writes the `rex` binary to `~/.local/bin` plus the server setup. On a systemd-enabled WSL the installer enables the `rex.socket`/`rex.service` user units and lingering, so the server starts at boot and survives logout; the script repeats `rex server install` explicitly because re-running it is safe. The installer exits non-zero when its own `rex server install` step fails — for example on a host where systemd is PID 1 but the user manager is absent — so the script treats a non-zero status as fatal only when no working `rex` binary was placed; a placed, runnable binary downgrades the failure to a warning. Without a systemd user session the script warns and the fallback is a manual `rex server start`.

Only the `preview` channel is published today; the channel choice and the revisit condition are recorded in `docs/adr/ADR-0026.md`. Re-running the installer upgrades Rex, so each bootstrap also refreshes the preview build.

## WSL default user

A bare `wsl` launch uses the distro's default user recorded in `/etc/wsl.conf`. The bootstrap runs `platforms/ubuntu-wsl/configureDistribution.sh` after the APT preparation step; it idempotently writes:

```ini
[user]
default=<invoking user>
```

Other sections and keys in `wsl.conf` are preserved, the script refuses to select `root`, and it is a no-op outside WSL. The change takes effect on the next distro start (`wsl --terminate Ubuntu` or `wsl --shutdown`).

The default *distro* that bare `wsl` selects is a Windows-side concern; `platforms/windows-11/converge.ps1` converges it through the `wsl-default` step (default `Ubuntu`, override with `PC_SETUP_WSL_DEFAULT_DISTRO`).

## Authentication and dotfiles

mise clones `rebuildup/dotfiles` to:

```text
~/.dotfiles
```

After the tool phase, pc-setup first fast-forwards the existing `~/.dotfiles` checkout to its canonical `main` ref (or clones it when absent), then the final bootstrap task runs:

```bash
~/.dotfiles/script/bootstrap
```

That flow owns:

- Git identity in `~/.gitconfig.local`
- GitHub browser authentication and credential helper
- private agent-config submodule checkout
- Infisical user login/access validation
- user-level symlink setup

Credentials are not stored in pc-setup.

## Workspace

Development repositories belong on the Linux filesystem at an explicitly selected project path; bootstrap does not create a general-purpose source root.

Do not use `/mnt/c` as the normal Git/build/watch/worktree workspace.

The root bootstrap checkout itself defaults to the managed deploy area:

```text
~/.local/share/pc-setup/deploy
```

## Verify

After the canonical fresh-setup one-liner above, the current Bash shell is already refreshed. If bootstrap was invoked directly without the trailing `source ~/.bashrc`, either source it manually or open a fresh shell, then run:

```bash
cd ~/.local/share/pc-setup/deploy
./platforms/ubuntu-wsl/verify.sh
```

A `FAIL` means the machine does not satisfy the declared baseline. Authentication/manual state may remain a `WARN`.

To capture version evidence without turning every current version into a desired-state pin:

```bash
mkdir -p snapshots
./platforms/ubuntu-wsl/verify.sh --snapshot \
  > "snapshots/ubuntu-wsl-$(date +%F).txt"
```

## Recovery path

If the downloaded root bootstrap cannot be used, install Git and mise only, then let mise do the rest:

```bash
sudo apt-get update
sudo apt-get install -y git curl ca-certificates
curl -fsSL https://mise.run/bash | sh
export PATH="$HOME/.local/bin:$PATH"

mkdir -p "$HOME/.local/share/pc-setup"
git clone --branch main --single-branch https://github.com/rebuildup/pc-setup.git "$HOME/.local/share/pc-setup/deploy"
cd "$HOME/.local/share/pc-setup/deploy"
./bootstrap.sh
source ~/.bashrc
```

Do not reconstruct the old package-by-package installation procedure manually.

## WSL boundary

The WSL distribution is treated as its own development machine. Windows-side installations and authentication do not imply the same tool/auth state inside WSL.

Windows-native applications are managed by the Windows pc-setup profile; the Linux development environment is managed here.

### デバイスとしての SSH 接続

通常の Ubuntu を独立した接続先として使う場合は、公開鍵ファイルを用意して
root で `./platforms/ubuntu-wsl/setup-ssh.sh basic 2222 clients.pub` を実行する。
秘密鍵は各クライアントに保持し、このファイルには許可する ed25519 公開鍵だけを置く。
既存 sshd の設定変更や既存ファイルの置換は拒否する。既に同じ設定なら再実行できる。
Herdr は通常ユーザーで起動する。SSH セットアップは Herdr を停止・再起動しない。

WSL NAT では、Windows の localhost 転送を利用できる。別端末からの経路は
既存のネットワークで確保する（例: Windows の既存 Tailscale Serve TCP 転送先を
`127.0.0.1:2222` にする）。新たな VPN や独自 gateway を必須にしない。
ポートは同時に起動する各ディストリビューションで重複させない。

接続定義の正本は dotfiles の self-hosted Infisical `/devices`。
作成・再作成後は実 instance ID と host key を照合して `devices register`、
削除時は `devices forget`、各クライアントで `devices sync` を行う。
停止中の WSL への接続は失敗させ、別インスタンスへ転送しない。

根拠: [Microsoft WSL networking](https://learn.microsoft.com/en-us/windows/wsl/networking)。

## TanStack Source

必要な場合だけ共通 global apply の後に `node scripts/toolchain/forge/sourceCli.mjs apply` を実行する。[署名・更新・復旧と任意の認証手順](../../docs/adr/ADR-0040.md)を参照。
