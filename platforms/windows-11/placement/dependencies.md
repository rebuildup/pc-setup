# ストレージ配置依存台帳（pc-setup#542 / ADR-0039）

外付け SSD（Micron CT1000X8SSD9、以下「対象 SSD」）への直接・間接依存を
棚卸しした正本。収集は 2026-12-15、対象 SSD 未接続の状態で実施
（D: の実データには一切アクセスしていない）。判定は ADR-0039 の
placement-guard と同じ物理デバイス基準。

## 判定基準

- **managed**: エージェント・managed execution・開発/常駐基盤が
  実行・配置・証跡に使う資産
- **user-owned**: 本人のプロジェクト・アプリ・ドキュメント・個人
task。SSD 未接続時に使えないことは異常ではなく、managed 依存に
  数えない（保全対象、移動/削除/上書き禁止）

## managed 資産の棚卸し

| 資産 | 旧配置 | 現配置 | disposition |
|---|---|---|---|
| fixture VM 一式（disk.qcow2, install media, unattend, OVMF_VARS, 脚本, ログ, 鍵 `id_fixture_agent`, probes-staged, forensic 成果物） | `D:\work\vm` | 喪失（SSD 未接続） | **再構築対象**。Git 正本 `execution/provisioning/fixture/` から再現可能。適格ストレージ（C: は現状 20 GiB 下限未達）または適格な別ホスト確保まで #520 認定試験は未実施のまま。鍵は throwaway で Git 非追跡のため再生成可（`gen-key.sh`） |
| QEMU ツール群（qemu-system-x86_64, qemu-img, qemu-nbd 等） | `D:\work\qemu` | 喪失 | winget/公式経路で適格ストレージへ再導入。`run-vm.sh` は `QEMU` env または PATH 解決 + placement-guard 検査に変更済み |
| fixture launcher（`run-vm.sh`, `manual/run-vm.sh`） | repo 内、既定 `VM_DIR=/d/work/vm`, `QEMU=/d/work/qemu/...` | 同左（repo 修正済み） | 既定値廃止・`VM_DIR` 必須化・placement-guard admission 追加（本ブランチ） |
| session-0 exec identity staging（`armed.json`, `ssh_config`, `bun.exe`, probes, `svc-agent.state.json`） | `C:\ProgramData\pc-setup\exec-identity` | 同左（C:、適格） | 依存なし。変更不要 |
| `svc-agent` account / profile / WSL distro（svc-agent 登録） | `C:\Users\svc-agent.UUU`, WSL VHDX は C: 配下 | 同左 | 依存なし |
| GHA self-hosted runners（Core/Desktop/Root） | `C:\actions-runner-*` | 同左 | 依存なし（session-0 S4U、#520 台帳どおり） |
| pc-setup deploy checkout / state / winwatch | `C:\Users\rebui\AppData\Local\pc-setup` | 同左 | 依存なし |
| dotfiles 本番 checkout / `~/.dotfiles` | `C:\Users\rebui\.dotfiles`, `C:\Users\rebui\src\dotfiles` | 同左 | 依存なし |
| 開発 repo 群（pc-setup, pc-setup-520/536/537/542 worktree, aude-skills, dotfiles, guard） | `C:\Users\rebui\src`, `Desktop` | 同左 | 依存なし |
| WSL distro backing（Ubuntu, tastile-perm） | `C:\Users\rebui\AppData\Local\wsl\{guid}\ext4.vhdx`, `C:\WSL\tastile-perm` | 同左 | 依存なし。Ubuntu VHDX は 86 GB で C: 圧迫要因（ADR-0035 の構造的逼迫として既知） |
| converge / verify / mise / tools | `C:\Users\rebui\.config\mise`, `AppData\Local\mise` | 同左 | 依存なし |
| ssh 設定・device alias・known_hosts | `C:\Users\rebui\.ssh` | 同左 | 依存なし（リモート実行先は ssh 越し、ローカル D: 非依存） |
| サービス（Win32_Service） | 全件 C:/Windows/System32 系 | 同左 | D: 参照サービスなし（実測） |
| 環境変数 PATH（User/Machine） | D: エントリなし | 同左 | 依存なし（実測） |
| symlink/junction（`C:\Users\rebui` 配下の reparse point 全件） | D: を指すものなし | 同左 | 依存なし（実測） |

## user-owned 資産（managed 依存に数えない・保全）

| 資産 | 配置 | 備考 |
|---|---|---|
| ユーザープロジェクト/文書/資料 | `D:\0_inbox`, `D:\1_projects`, `D:\3_docs` | git safe.directory・`.claude.json`/`.codex` project 履歴に D: パスが残るが、未接続時は単に対象不在。履歴保全のため削除しない |
| Adobe Creative Cloud 製品 | `D:\4_apps\adobe` | Run key `Adobe Acrobat Synchronizer`、task `AE-Launch-Devin` が参照。ユーザーアプリであり managed 基盤ではない |
| Hermes Gateway 等の個人 automation | `D:\6_llm\state\hermes` | task `Hermes_Gateway` が参照。ユーザー常駐物。未接続時は起動失敗するが異常扱いしない。恒常的に必要なら移設は owner 判断 |
| IdoBata 日次 automation | `D:\1_projects\discord` | task `IdoBata-HealthCheck`（`/d/1_projects/discord/run-ido-healthcheck.sh`）と `IdoBata-U3-Backup` が参照。credential-matrix でも「keep・user automation」判定済み。managed execution route ではない |
| tmp-*/ty-*/typlus-* Adobe 系 task 多数 | `D:\4_apps\adobe` 実行 + `C:\Users\rebui` 側 jsx | ワンショット診断/テスト残骸。#528 の削除候補群に含まれる（承認待ち、今回は触らない） |
| FlashBeat.win 等の D: 上 repo の mise 設定 | `D:\work\FlashBeat.win\mise.toml` 等 | converge ログに warning として出るのみで managed 経路ではない |

## 未移行/未認定の明示（#542 proof 3）

- **#520/#524 fixture 認定試験（T3/T8 live + BOUNDARY verdict）**: 未実施。
  旧 fixture の唯一の実体が対象 SSD 上にあったため喪失。C: は現状
  約 13.5 GiB 空きで ADR-0035 下限 20 GiB を下回り、fixture に必要な
  ~45 GiB + 余裕を満たせない。再開には (a) C: の恒常的な容量回復
  （VHDX 圧縮等は人間判断）、または (b) `device-lab-win` 等の適格な
  別ホストの復旧・選定が必要。現時点で両方とも未成立。
- **QEMU 再導入**: 未実施（適格ストレージへの winget 導入は容量に
  余裕ができてから。バイナリ自体は小さいが fixture 再構築と同時が効率的）。
- **removable volume 拒否の実機検証**: guard の BusType/DriveType 判定は
  実装済みだが、対象 SSD 再接続時の実測は未実施（接続を前提にしない）。
- **C: 空き容量の ADR-0035 下限割れ**: 13.5 GiB < 20 GiB。fixture とは
  別件の逼迫であり、res#94 系の hygiene/人間判断案件として扱う。

## 収集方法（D: 非依存で安全に確認可能な範囲）

- `Get-Disk` / `Get-PhysicalDisk` / `Get-Volume` / `Get-Partition`
- `Get-ScheduledTask` Actions・`Win32_Service.PathName`・Run key・
  User/Machine 環境変数 PATH
- `HKCU\...\Lxss` の WSL BasePath、reparse point 走査
- repo 内 grep（`D:` / `/mnt/d` / `work/vm` / `work/qemu`）
- `C:\ProgramData\pc-setup\exec-identity\*.json`, `ssh_config`
- 過去の converge/verify ログ（`AppData\Local\pc-setup\state\logs`）
